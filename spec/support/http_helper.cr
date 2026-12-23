# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "pg"
require "base64"
require "http"
require "json"
require "kemal"

require "../../src/app/discovery_cache"
require "../../src/http/auth_handler"
require "../../src/oauth/origin_cache"
require "./http_debug"
require "./redis_helper"

# ── Shared HTTP test helpers ─────────────────────────────────────────────────

module HTTPTest
  @@initialized : Bool = false
  @@chain_handler : HTTP::Handler? = nil

  # Full initialization: register routes, build the handler chain via Kemal,
  # and chain the next pointers exactly once. Safe to call from every spec
  # file — subsequent calls are no-ops.
  def self.init
    return if @@initialized
    @@initialized = true

    Facet::HTTP::Server.routes
    Kemal.config.setup
    install_recorder
    chain_handlers

    # Disable AuthHandler in test mode — tests use AuthContext.system
    Facet::HTTP::AuthHandler.enabled = false
  end

  # Inserts the spec exception recorder into Kemal's handler array, right
  # after Kemal's `ExceptionHandler`.
  #
  # It must live in the array itself, not in a private chain copy: any
  # `HTTP::Server` built from `Kemal.config.handlers` — the shutdown spec's
  # real `Kemal.run` included — re-derives the `next` pointers from that
  # array (`HTTP::Server.build_middleware`), which would silently drop a
  # recorder that exists only in a private copy. See `SpecHttpDebug`.
  private def self.install_recorder : Nil
    handlers = Kemal.config.handlers
    return if handlers.any?(SpecHttpDebug::Recorder)
    if idx = handlers.index { |h| h.is_a?(Kemal::ExceptionHandler) }
      handlers.insert(idx + 1, SpecHttpDebug::Recorder.new)
    end
  end

  def self.chain_handlers : Nil
    return if @@chain_handler

    all = Kemal.config.handlers
    first = all.first
    cur = first

    if all.size > 1
      all[1..].each do |h|
        cur.next = h
        cur = h
      end
    end
    cur.next = nil
    @@chain_handler = first
  end

  def self.handler
    @@chain_handler
  end
end

def chain_handlers : Nil
  HTTPTest.chain_handlers
end

# Call a request through the full Kemal middleware/route stack.
# If Kemal's ExceptionHandler renders HTML, converts it to JSON.
#
# Leaves the fiber-local `auth_context` untouched — callers that pre-pin
# an `AuthContext` on `Fiber.current` (the preview-session spec builds a
# real cookie token via the AuthHandler, then runs as system) keep it. Use
# `call_api_as` to override the principal explicitly.
#
# First-party-client default: a request with no `X-Requested-With` key
# gets one, mirroring what the browser client sends on every mutating
# call (see `apiFetch`). CSRF negative-path specs use `call_api_raw` to
# send the request exactly as built.
def call_api(request : HTTP::Request) : HTTP::Client::Response
  apply_default_csrf_header(request)
  io = IO::Memory.new
  response = HTTP::Server::Response.new(io)
  context = HTTP::Server::Context.new(request, response)
  run_handler(io, context)
end

# Call a request through the full Kemal middleware/route stack with a
# specific auth context pinned on the fiber.
#
# - `auth_context = nil` — clears the fiber-local state so the request runs
#   through `Helpers.auth_context`'s fallback (system in test mode).
# - A real `AuthContext` — pins it on the fiber for this call (exercises the
#   non-system code paths — the standalone artifact upload route, RBAC gates
#   — without the JWT round-trip).
#
# To preserve whatever the caller pre-set on the fiber, use `call_api`
# instead. Adds the default `X-Requested-With` header like `call_api` —
# use `call_api_raw_as` for the raw request shape.
def call_api_as(request : HTTP::Request, auth_context : Facet::RBAC::AuthContext?) : HTTP::Client::Response
  apply_default_csrf_header(request)
  io = IO::Memory.new
  response = HTTP::Server::Response.new(io)
  context = HTTP::Server::Context.new(request, response)
  Fiber.current.auth_context = auth_context
  run_handler(io, context)
end

# `call_api` without the default `X-Requested-With` header — the escape
# hatch for CSRF negative-path specs, which must control the header's
# presence (or its emptiness) themselves.
def call_api_raw(request : HTTP::Request) : HTTP::Client::Response
  io = IO::Memory.new
  response = HTTP::Server::Response.new(io)
  context = HTTP::Server::Context.new(request, response)
  run_handler(io, context)
end

# `call_api_as` without the default `X-Requested-With` header — the raw
# escape hatch for CSRF negative-path specs that also pin the principal.
def call_api_raw_as(request : HTTP::Request, auth_context : Facet::RBAC::AuthContext?) : HTTP::Client::Response
  io = IO::Memory.new
  response = HTTP::Server::Response.new(io)
  context = HTTP::Server::Context.new(request, response)
  Fiber.current.auth_context = auth_context
  run_handler(io, context)
end

# Adds the browser-client default CSRF header when the request carries no
# `X-Requested-With` key at all. A value the caller set — including an
# empty one — is never overwritten.
private def apply_default_csrf_header(request : HTTP::Request) : Nil
  return if request.headers.has_key?("X-Requested-With")
  request.headers["X-Requested-With"] = "XMLHttpRequest"
end

# Drives the configured Kemal handler chain on a freshly built context and
# normalises the response into a `HTTP::Client::Response` — error-path JSON
# hardening is shared by `call_api` and `call_api_as`.
private def run_handler(io : IO::Memory, context : HTTP::Server::Context) : HTTP::Client::Response
  response = context.response
  request_line = "#{context.request.method} #{context.request.path}"
  log_mark = SpecLogCapture.mark
  Fiber.current.spec_http_exception = nil

  begin
    HTTPTest.handler.not_nil!.call(context)
  rescue ex
    # Exception escaped the handler chain (unlikely since Kemal::ExceptionHandler
    # catches most things, but we catch what we can).
    io.clear
    response_for_error = HTTP::Server::Response.new(io)
    response_for_error.status_code = 500
    response_for_error.content_type = "application/json"
    response_for_error.print({
      error:     ex.message,
      exception: ex.class.name,
      backtrace: ex.backtrace?.try(&.first(10)),
    }.to_json)

    response_for_error.close rescue nil
    io.rewind
    return HTTP::Client::Response.from_io(io, decompress: false)
  end

  response.close rescue nil
  io.rewind
  raw = HTTP::Client::Response.from_io(io, decompress: false)

  # If the response body looks like HTML (Kemal ExceptionHandler rendered it),
  # convert to a JSON error.
  if raw.status_code >= 400 && !raw.body.starts_with?('{') && !raw.body.starts_with?('[') && !raw.body.starts_with?('"')
    clean_body = raw.body.gsub(/<[^>]*>/, " ").squeeze(' ').strip[0..200]
    json_body = {error: clean_body}.to_json
    raw = HTTP::Client::Response.new(
      raw.status_code,
      body: json_body,
      headers: HTTP::Headers{"Content-Type" => "application/json"}
    )
  end

  # Test diagnostics: merge the recorder-captured exception and the
  # ERROR-level log lines emitted during the request into every 5xx body,
  # and echo them on STDERR — a failing spec then shows *why* the call
  # failed, not just that it returned 500. See SpecHttpDebug / SpecLogCapture.
  if raw.status_code >= 500
    raw = SpecHttpDebug.enrich(
      raw, request_line,
      Fiber.current.spec_http_exception,
      SpecLogCapture.since(log_mark),
    )
  end

  raw
end

# Sends a GET with arbitrary headers.
def get_with_headers(path : String, headers : Hash(String, String) = {} of String => String) : HTTP::Client::Response
  h = HTTP::Headers.new
  headers.each { |k, v| h[k] = v }
  request = HTTP::Request.new("GET", path, headers: h)
  call_api(request)
end

# Parses an HTTP response body as JSON.
def body_json(response : HTTP::Client::Response) : JSON::Any
  JSON.parse(response.body)
end

# Enables the auth handler around one example and clears Redis state.
def with_http_auth_handler(example, *, redis : Bool = true) : Nil
  redis_cleanup if redis
  Facet::HTTP::AuthHandler.enabled = true
  begin
    example.run
  ensure
    Facet::HTTP::AuthHandler.enabled = false
    redis_cleanup if redis
  end
end

# Enables the auth handler and resets the OAuth origin cache around one example.
def with_oauth_http_auth_handler(example, *, device_redis : Bool = false, discovery_cache : Bool = false) : Nil
  redis_cleanup
  cleanup_device_redis if device_redis
  Facet::HTTP::AuthHandler.enabled = true
  Facet::OAuth::OriginCache.reset
  Facet::App::DiscoveryCache.reset if discovery_cache
  begin
    example.run
  ensure
    Facet::HTTP::AuthHandler.enabled = false
    Facet::OAuth::OriginCache.reset
    Facet::App::DiscoveryCache.reset if discovery_cache
    redis_cleanup
    cleanup_device_redis if device_redis
  end
end

# Asserts an HTTP response status code and prints the response body
# (including error message / details / backtrace) on failure.
def assert_http_status(response : HTTP::Client::Response, expected_status : Int32) : Nil
  if response.status_code != expected_status
    STDERR.puts "─" * 70
    STDERR.puts "HTTP Status mismatch: expected #{expected_status}, got #{response.status_code}"
    STDERR.puts "Response body: #{response.body}"
    STDERR.puts "─" * 70
  end
  response.status_code.should eq(expected_status)
end

# Builds a `DB::ConnectionLost` error from a live connection.
def lost_connection_error : DB::ConnectionLost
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

# Builds a PostgreSQL admin-shutdown error (SQLSTATE 57P01).
def admin_shutdown_error : PQ::PQError
  PQ::PQError.new([
    PQ::Frame::ErrorResponse::Field.new(:severity, "FATAL", 'S'.ord.to_u8),
    PQ::Frame::ErrorResponse::Field.new(:code, "57P01", 'C'.ord.to_u8),
    PQ::Frame::ErrorResponse::Field.new(:message, "terminating connection due to administrator command", 'M'.ord.to_u8),
  ])
end

# A 1x1 PNG used by artifact upload specs.
def tiny_png_bytes : Bytes
  Base64.decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAvCBxjw=")
end

# Fetches an import/export job status document.
def import_export_get_status(domain : String, doctype : String, job_id : String) : HTTP::Client::Response
  call_api(HTTP::Request.new("GET", "/Api/#{domain}/#{doctype}/import_export/#{job_id}"))
end

# POSTs a JSON body with the CSRF header.
def post_json_http(path, body) : HTTP::Client::Response
  headers = HTTP::Headers{"Content-Type" => "application/json", "X-Requested-With" => "XMLHttpRequest"}
  call_api(HTTP::Request.new("POST", path, headers: headers, body: body))
end

# POSTs a JSON body without the CSRF header.
def post_json_no_csrf_http(path, body) : HTTP::Client::Response
  headers = HTTP::Headers{"Content-Type" => "application/json"}
  call_api_raw(HTTP::Request.new("POST", path, headers: headers, body: body))
end
