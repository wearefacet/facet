# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../../spec_helper"
require "json"

require "../../../src/jobs"
require "../../../src/http/server"
require "../../../src/domain/portable"
require "../../support/http_helper"

# Specs for the portable-domain HTTP routes: enqueue, status, download.
#
# The export/import *services* are covered by `import_export_spec.cr`; here
# the concern is the HTTP contract — the gates (read for export, write for
# import), the synchronous validations, the requester-scoped status and
# download routes, and the job rows the routes stage.
#
# Tests run with `AuthHandler` disabled: `call_api` answers as system, and
# `call_api_as` pins a specific `AuthContext` for the RBAC paths.

private def portable_http_reseed_core(db) : Nil
  restore_seeded_baseline(db)
  Facet::Doctype::DefinitionStore.cache.clear
end

# A small live domain with one doctype — enough for a real export bundle.
private def portable_http_seed_domain(db, name : String) : Nil
  Facet::Mutation::Client.create(
    db, "core", "Domain",
    doc_id: name,
    content: %({"description": "http test #{name}", "color": "teal"}),
    actioner_id: "system:test",
  )

  Facet::Mutation::Client.create(
    db, "core", "DocType",
    doc_id: "#{name}.Widget",
    content: %({
      "doctype": "Widget",
      "domain": "#{name}",
      "schema_version": 1,
      "search": "{{ name }}",
      "fields": {"name": {"type": "string"}}
    }),
    meta: %({"parent_id": "#{name}"}),
    actioner_id: "system:test",
  )
end

private def portable_http_draft_domain(db, name : String) : Nil
  Facet::Mutation::Client.create(
    db, "core", "Domain",
    doc_id: name,
    content: %({"draft": true}),
    actioner_id: "system:test",
  )
end

# Exports the domain and zips it — the natural way to produce a valid
# bundle for the import route.
private def portable_http_bundle_zip(db, name : String, with_documents : Bool = false) : Bytes
  result = Facet::Domain::Portable::Export.call(db, name, with_documents: with_documents)
  result.should be_a(Facet::Domain::Portable::Export::Result)
  bundle = result.as(Facet::Domain::Portable::Export::Result).bundle
  begin
    path = File.tempname("spec-bundle", ".zip")
    Facet::Domain::Portable::Archive.write(bundle, path)
    bytes = File.read(path).to_slice
    File.delete?(path)
    bytes
  ensure
    bundle.close
  end
end

private def portable_http_bundle_tar_gz(db, name : String, with_documents : Bool = false) : Bytes
  result = Facet::Domain::Portable::Export.call(db, name, with_documents: with_documents)
  result.should be_a(Facet::Domain::Portable::Export::Result)
  bundle = result.as(Facet::Domain::Portable::Export::Result).bundle
  begin
    path = File.tempname("spec-bundle", ".tar.gz")
    Facet::Domain::Portable::Archive.write(bundle, path)
    bytes = File.read(path).to_slice
    File.delete?(path)
    bytes
  ensure
    bundle.close
  end
end

private def post_domain_export(domain : String, query : String = "", csrf : Bool = true) : HTTP::Client::Response
  headers = HTTP::Headers.new
  headers["X-Requested-With"] = "XMLHttpRequest" if csrf
  suffix = query.empty? ? "" : "?#{query}"
  request = HTTP::Request.new("POST", "/Api/core/Domain/#{domain}/export#{suffix}", headers)
  # Raw dispatch: the csrf flag owns the header's presence, so the harness
  # default must not re-add it.
  call_api_raw(request)
end

private def post_domain_export_as(domain : String, query : String, auth : Facet::RBAC::AuthContext) : HTTP::Client::Response
  suffix = query.empty? ? "" : "?#{query}"
  request = HTTP::Request.new("POST", "/Api/core/Domain/#{domain}/export#{suffix}",
    headers: HTTP::Headers{"X-Requested-With" => "XMLHttpRequest"})
  call_api_as(request, auth)
end

private def post_domain_import(bytes : Bytes, query : String = "", csrf : Bool = true) : HTTP::Client::Response
  headers = HTTP::Headers{"Content-Type" => "application/zip"}
  headers["X-Requested-With"] = "XMLHttpRequest" if csrf
  suffix = query.empty? ? "" : "?#{query}"
  request = HTTP::Request.new("POST", "/Api/core/Domain/import#{suffix}", headers, body: bytes)
  # Raw dispatch: the csrf flag owns the header's presence, so the harness
  # default must not re-add it.
  call_api_raw(request)
end

private def post_domain_import_as(
  bytes : Bytes,
  query : String,
  auth : Facet::RBAC::AuthContext,
) : HTTP::Client::Response
  suffix = query.empty? ? "" : "?#{query}"
  request = HTTP::Request.new(
    "POST",
    "/Api/core/Domain/import#{suffix}",
    headers: HTTP::Headers{"Content-Type" => "application/zip", "X-Requested-With" => "XMLHttpRequest"},
    body: bytes,
  )
  call_api_raw_as(request, auth)
end

private def portable_http_zip_of(bundle : Facet::Domain::Portable::Archive::Bundle) : Bytes
  path = File.tempname("spec-bundle", ".zip")
  Facet::Domain::Portable::Archive.write(bundle, path)
  bytes = File.read(path).to_slice
  File.delete?(path)
  bytes
end

private def get_domain_status(job_id : String) : HTTP::Client::Response
  call_api(HTTP::Request.new("GET", "/Api/core/Domain/import_export/#{job_id}"))
end

private def get_domain_download(job_id : String) : HTTP::Client::Response
  call_api(HTTP::Request.new("GET", "/Api/core/Domain/import_export/#{job_id}/download"))
end

private def body_json(response : HTTP::Client::Response) : JSON::Any
  JSON.parse(response.body)
end

# One `domain_export` job in pending state, exactly as the enqueue route
# stages it.
private def seed_pending_domain_export(
  db,
  domain : String,
  account_id : String,
  role_id : String? = nil,
  app_id : String? = nil,
  api_key_id : String? = nil,
) : String
  payload = {
    "domain"     => JSON::Any.new(domain),
    "account_id" => JSON::Any.new(account_id),
  } of String => JSON::Any
  payload["role_id"] = JSON::Any.new(role_id) if role_id
  payload["app_id"] = JSON::Any.new(app_id) if app_id
  payload["api_key_id"] = JSON::Any.new(api_key_id) if api_key_id
  id = Facet::Util::ScriptHelpers.ulid
  Facet::Jobs::Queries.insert(db, id, Facet::Domain::Portable::ExportJob::KIND, JSON.parse(payload.to_json),
    max_attempts: 1, backoff: [] of Int32, lease_ttl_s: 600)
  id
end

# Creates one active app.App projection with a required read grant on
# *target* — the minimal live app fixture the download recheck reads.
private def create_portable_route_app(db, app_id : String, target : String) : Nil
  content = JSON::Any.new({
    "slug"   => JSON::Any.new(app_id),
    "name"   => JSON::Any.new("Portable Route App"),
    "status" => JSON::Any.new("active"),
    "grants" => JSON::Any.new([
      JSON::Any.new({
        "target"  => JSON::Any.new(target),
        "actions" => JSON::Any.new([
          JSON::Any.new({
            "name"     => JSON::Any.new("read"),
            "required" => JSON::Any.new(true),
          }),
        ]),
      }),
    ]),
  })
  Facet::Mutation::Client.create(db, "app", "App", doc_id: app_id, content: content.to_json, actioner_id: "system")
end

private def portable_caller_auth(
  db,
  account_id : String,
  role_id : String,
  app_id : String? = nil,
  api_key_id : String? = nil,
) : Facet::RBAC::AuthContext
  Facet::ImportExport::CallerContext.rebuild(db, Facet::ImportExport::CallerContext::Caller.new(
    account_id: account_id,
    role_id: role_id,
    app_id: app_id,
    api_key_id: api_key_id,
  ))
end

# Claims one row and records the outcome the way the worker does — the
# synchronous counterpart of the wait-mode worker path.
private def run_claimed_domain_job(db, job_id : String) : Nil
  claimed = Facet::Jobs::Queries.claim(db, "spec-worker", 600, 10)
  job = claimed.find! { |j| j.id == job_id }
  case job.kind
  when Facet::Domain::Portable::ExportJob::KIND
    result = Facet::Domain::Portable::ExportJob.new.execute(job)
  else
    result = Facet::Domain::Portable::ImportJob.new.execute(job)
  end
  case result.status
  in .succeeded?
    Facet::Jobs::Queries.write_succeeded(db, job.id, result: result.result)
  in .failed?
    Facet::Jobs::Queries.write_failed(db, job.id, error: result.error, result: result.result, backoff_seconds: job.backoff)
  end
end

private def install_portable_enqueue_only_manager : Facet::Jobs::Manager
  mgr = Facet::Jobs::Manager.new(handlers: {
    Facet::Domain::Portable::ExportJob::KIND => Facet::Domain::Portable::ExportJob,
    Facet::Domain::Portable::ImportJob::KIND => Facet::Domain::Portable::ImportJob,
  } of String => Facet::Jobs::Handler.class)
  Facet::Jobs::Manager.instance = mgr
  mgr
end

private def with_domain_worker(& : Facet::Jobs::Worker -> Nil) : Nil
  worker = Facet::Jobs::Worker.new(
    poll_interval_s: 0.01,
    handlers: {
      Facet::Domain::Portable::ExportJob::KIND => Facet::Domain::Portable::ExportJob,
      Facet::Domain::Portable::ImportJob::KIND => Facet::Domain::Portable::ImportJob,
    } of String => Facet::Jobs::Handler.class,
  )
  worker.start
  begin
    yield worker
  ensure
    stop_worker_draining(worker)
  end
end

# Runs the real export handler, then invokes a spec-supplied callback before
# returning the result. Lets a wait-mode spec revoke authorization after the
# worker's gate passed but before the HTTP route streams the zip.
private class HookedExportJob < Facet::Domain::Portable::ExportJob
  @@after_execute : Proc(Facet::Jobs::Job, Nil)? = nil

  def self.after_execute=(callback : Proc(Facet::Jobs::Job, Nil)?) : Nil
    @@after_execute = callback
  end

  def execute(job : Facet::Jobs::Job) : Facet::Jobs::Handler::Result
    result = super
    @@after_execute.try(&.call(job))
    result
  end
end

private def with_hooked_domain_worker(
  after_execute : Proc(Facet::Jobs::Job, Nil),
  & : Facet::Jobs::Worker -> Nil
) : Nil
  HookedExportJob.after_execute = after_execute
  worker = Facet::Jobs::Worker.new(
    poll_interval_s: 0.01,
    handlers: {
      Facet::Domain::Portable::ExportJob::KIND => HookedExportJob,
      Facet::Domain::Portable::ImportJob::KIND => Facet::Domain::Portable::ImportJob,
    } of String => Facet::Jobs::Handler.class,
  )
  worker.start
  begin
    yield worker
  ensure
    stop_worker_draining(worker)
    HookedExportJob.after_execute = nil
  end
end

# Simulates a legacy export job result without the authorization
# fingerprint the download and wait-mode routes require.
private class FingerprintlessExportJob < Facet::Domain::Portable::ExportJob
  def execute(job : Facet::Jobs::Job) : Facet::Jobs::Handler::Result
    result = super
    body = result.result.try(&.as_h?) || return result
    copy = body.dup
    copy.delete("authorization_fingerprint")
    Facet::Jobs::Handler::Result.new(
      status: result.status,
      error: result.error,
      result: JSON.parse(copy.to_json),
    )
  end
end

private def with_fingerprintless_domain_worker(& : Facet::Jobs::Worker -> Nil) : Nil
  worker = Facet::Jobs::Worker.new(
    poll_interval_s: 0.01,
    handlers: {
      Facet::Domain::Portable::ExportJob::KIND => FingerprintlessExportJob,
      Facet::Domain::Portable::ImportJob::KIND => Facet::Domain::Portable::ImportJob,
    } of String => Facet::Jobs::Handler.class,
  )
  worker.start
  begin
    yield worker
  ensure
    stop_worker_draining(worker)
  end
end

private def reader_auth(account_id : String = "iam.Account.reader") : Facet::RBAC::AuthContext
  Facet::RBAC::AuthContext.authenticated(account_id, rbac_role([rbac_perm("read", "core.Domain")], "domain_reader"))
end

private def writer_auth(account_id : String = "iam.Account.writer") : Facet::RBAC::AuthContext
  perms = [
    rbac_perm("read", "core.Domain"),
    rbac_perm("create", "core.Domain"),
    rbac_perm("update", "core.Domain"),
  ]
  Facet::RBAC::AuthContext.authenticated(account_id, rbac_role(perms, "domain_writer"))
end

private def viewer_auth(account_id : String = "iam.Account.viewer") : Facet::RBAC::AuthContext
  Facet::RBAC::AuthContext.authenticated(account_id, rbac_role([] of Facet::RBAC::Permission, "domain_nobody"))
end

describe Facet::Domain::Portable::Routes, tags: "db" do
  before_each do
    Facet::Config.reset!
    Facet::Config.instance
    HTTPTest.init

    Facet::Jobs::Manager.reset!
    with_db(&.exec("DELETE FROM background_jobs"))
    with_db(&.exec("DELETE FROM notifications"))
  end

  describe "export enqueue" do
    it "answers 202 with job_id and status_url and stages a pending job" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "zipexp")

        response = post_domain_export("zipexp")
        response.status_code.should eq(202)
        body = body_json(response)
        job_id = body["job_id"].as_s
        body["status_url"].as_s.should eq("/Api/core/Domain/import_export/#{job_id}")

        row = Facet::Jobs::Queries.find(db, job_id).not_nil!
        row.kind.should eq("domain_export")
        row.payload["domain"].as_s.should eq("zipexp")
        row.payload["account_id"].as_s.should eq("system")
        row.max_attempts.should eq(1)
        status, lease = db.query_one(
          "SELECT status, lease_ttl_s FROM background_jobs WHERE id = $1", job_id,
          as: {String, Int32?},
        )
        status.should eq("pending")
        lease.should eq(3600)
      end
    end

    it "answers 404 for an unknown domain" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)

        request = HTTP::Request.new("POST", "/Api/core/Domain/zipmissing/export",
          headers: HTTP::Headers{"X-Requested-With" => "XMLHttpRequest"})
        response = call_api_as(request, reader_auth)
        response.status_code.should eq(404)
        body_json(response)["error"].as_s.should eq("Not found")
      end
    end

    it "answers 404 (non-disclosing) when the caller lacks read on core.Domain" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "zipden")

        request = HTTP::Request.new("POST", "/Api/core/Domain/zipden/export",
          headers: HTTP::Headers{"X-Requested-With" => "XMLHttpRequest"})
        response = call_api_as(request, viewer_auth)
        response.status_code.should eq(404)
      end
    end

    it "answers 422 for a draft domain" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_draft_domain(db, "zipdraft")

        response = post_domain_export("zipdraft")
        response.status_code.should eq(422)
        body_json(response)["error"].as_s.should contain("draft")
      end
    end

    it "answers 403 without the CSRF header" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "zipcsrf")

        response = post_domain_export("zipcsrf", csrf: false)
        response.status_code.should eq(403)
      end
    end
  end

  describe "import enqueue" do
    it "answers 202, stages an ownerless artifact, and carries the payload" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "zipsrc")
        bytes = portable_http_bundle_zip(db, "zipsrc")

        response = post_domain_import(bytes, "into=ziptgt")
        response.status_code.should eq(202)
        body = body_json(response)
        job_id = body["job_id"].as_s
        body["target_domain"].as_s.should eq("ziptgt")
        body["status_url"].as_s.should eq("/Api/core/Domain/import_export/#{job_id}")

        row = Facet::Jobs::Queries.find(db, job_id).not_nil!
        row.kind.should eq("domain_import")
        row.payload["into"].as_s.should eq("ziptgt")
        row.payload["merge"].as_bool.should be_false

        artifact_id = row.payload["bundle_artifact_id"].as_s
        artifact = Facet::Artifact::Store.find_artifact(db, artifact_id).not_nil!
        artifact.mime_type.should eq("application/zip")
        # Ownerless: no artifact_owners row.
        owners = db.query_one(
          "SELECT count(*) FROM artifact_owners WHERE artifact_id = $1", artifact_id, as: Int64)
        owners.should eq(0)
      end
    end

    it "answers 422 for a body that is not an archive" do
      install_portable_enqueue_only_manager
      response = post_domain_import("plain text".to_slice)
      response.status_code.should eq(422)
      body_json(response)["error"].as_s.should contain("zip or tar.gz")
    end

    it "answers 422 for a structurally broken zip" do
      install_portable_enqueue_only_manager
      response = post_domain_import(Bytes[0x50, 0x4b, 0x03, 0x04, 0x00, 0x00])
      response.status_code.should eq(422)
      body_json(response)["error"].as_s.should contain("Unreadable bundle")
    end

    it "answers 413 once the body passes the upload cap" do
      install_portable_enqueue_only_manager
      cap = Facet::Config.instance.artifact.max_upload_bytes
      # One byte past the cap: the spool drains the remainder and answers 413.
      oversized = Bytes.new(cap.to_i + 1, 0x61_u8)
      response = post_domain_import(oversized)
      response.status_code.should eq(413)
      body_json(response)["error"].as_s.should contain("maximum allowed size")
    end

    it "deletes the spooled upload on the 413 answer" do
      install_portable_enqueue_only_manager
      before = Dir.glob(File.join(Dir.tempdir, "*facet-domain-import*")).size
      cap = Facet::Config.instance.artifact.max_upload_bytes
      # Well past the hard ceiling: the spool stops draining and answers 413.
      oversized = Bytes.new(cap.to_i * 2 + 1, 0x61_u8)
      post_domain_import(oversized).status_code.should eq(413)
      Dir.glob(File.join(Dir.tempdir, "*facet-domain-import*")).size.should eq(before)
    end

    it "answers 422 for a bundle carrying document data" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "zipdocs")
        Facet::Mutation::Client.create(
          db, "zipdocs", "Widget",
          doc_id: "zipdocs.Widget.1",
          content: %({"name": "one"}),
          actioner_id: "system:test",
        )
        bytes = portable_http_bundle_zip(db, "zipdocs", with_documents: true)

        response = post_domain_import(bytes, "into=zipnew")
        response.status_code.should eq(422)
        body_json(response)["error"].as_s.should contain("definition-only")
      end
    end

    it "closes tar scratch after a document-data refusal" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "zipdocsclose")
        Facet::Mutation::Client.create(
          db, "zipdocsclose", "Widget",
          doc_id: "zipdocsclose.Widget.1",
          content: %({"name": "one"}),
          actioner_id: "system:test",
        )
        bytes = portable_http_bundle_tar_gz(db, "zipdocsclose", with_documents: true)
        pattern = File.join(Dir.tempdir, "*facet-domain-bundle-extract*")
        before = Dir.glob(pattern).sort!

        response = post_domain_import(bytes, "into=zipdocsclosenew")
        response.status_code.should eq(422)
        Dir.glob(pattern).sort!.should eq(before)
      end
    end

    it "closes tar scratch after a successful import stage" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "ziptarstage")
        bytes = portable_http_bundle_tar_gz(db, "ziptarstage")
        pattern = File.join(Dir.tempdir, "*facet-domain-bundle-extract*")
        before = Dir.glob(pattern).sort!

        response = post_domain_import(bytes, "into=ziptarstagenew")
        response.status_code.should eq(202)
        Dir.glob(pattern).sort!.should eq(before)
      end
    end

    it "answers 409 when the target exists and merge is off" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "zipconflict")
        portable_http_seed_domain(db, "zipothersrc")
        bytes = portable_http_bundle_zip(db, "zipothersrc")

        response = post_domain_import(bytes, "into=zipconflict")
        response.status_code.should eq(409)
        body_json(response)["error"].as_s.should contain("merge=true")
      end
    end

    it "answers 422 for an invalid into name" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "zipnamesrc")
        bytes = portable_http_bundle_zip(db, "zipnamesrc")

        response = post_domain_import(bytes, "into=Bad_Name")
        response.status_code.should eq(422)
        body_json(response)["error"].as_s.should contain("Target name")
      end
    end

    it "answers 403 when the caller lacks write access and never leaks existence" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "zipwriteden")
        portable_http_seed_domain(db, "zipwriteden2")
        bytes = portable_http_bundle_zip(db, "zipwriteden")

        request = HTTP::Request.new("POST", "/Api/core/Domain/import?into=zipwriteden2",
          headers: HTTP::Headers{"Content-Type" => "application/zip", "X-Requested-With" => "XMLHttpRequest"},
          body: bytes)
        # A merge onto an existing domain needs update; the viewer has none.
        response = call_api_as(request, viewer_auth)
        response.status_code.should eq(403)

        # A fresh import needs create; the viewer has none — and the
        # 403 must come before any 409-style existence answer.
        fresh_request = HTTP::Request.new("POST", "/Api/core/Domain/import?into=zipbrandnew",
          headers: HTTP::Headers{"Content-Type" => "application/zip", "X-Requested-With" => "XMLHttpRequest"},
          body: bytes)
        fresh = call_api_as(fresh_request, viewer_auth)
        fresh.status_code.should eq(403)
      end
    end

    it "answers 403 when the caller lacks create on core.DocType for a fresh import" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "zipauthsrc")
        bytes = portable_http_bundle_zip(db, "zipauthsrc")

        auth = Facet::RBAC::AuthContext.authenticated("iam.Account.zipauthdt",
          rbac_role([rbac_perm("create", "core.Domain")], "zipauth_doctype"))
        response = post_domain_import_as(bytes, "into=zipauthtgt", auth)
        response.status_code.should eq(403)
        body_json(response)["error"].as_s.should contain("create on core.DocType")

        jobs = db.query_one(
          "SELECT COUNT(*) FROM background_jobs WHERE kind = 'domain_import' AND payload->>'into' = 'zipauthtgt'",
          as: Int64)
        jobs.should eq(0)
        artifacts = db.query_one("SELECT COUNT(*) FROM artifacts WHERE filename = 'zipauthsrc.facet-domain.zip'", as: Int64)
        artifacts.should eq(0)
      end
    end

    it "answers 403 when the caller lacks update on core.DocType for a merge import" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "zipauthmsrc")
        portable_http_seed_domain(db, "zipauthmtgt")
        bytes = portable_http_bundle_zip(db, "zipauthmsrc")

        auth = Facet::RBAC::AuthContext.authenticated("iam.Account.zipauthmd",
          rbac_role([rbac_perm("update", "core.Domain")], "zipauth_merge_domain"))
        response = post_domain_import_as(bytes, "into=zipauthmtgt&merge=true", auth)
        response.status_code.should eq(403)
        body_json(response)["error"].as_s.should contain("update on core.DocType")

        jobs = db.query_one(
          "SELECT COUNT(*) FROM background_jobs WHERE kind = 'domain_import' AND payload->>'into' = 'zipauthmtgt'",
          as: Int64)
        jobs.should eq(0)
      end
    end

    it "answers 403 when the caller lacks create on core.DocumentView for a bundled view" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "zipviewsrc")
        Facet::Mutation::Client.create(
          db, "core", "DocumentView",
          doc_id: "zipviewsrc.Widget.view",
          content: %({"parent_doctype": "zipviewsrc.Widget", "kind": "view"}),
          meta: %({"parent_id": "zipviewsrc.Widget"}),
          actioner_id: "system:test",
        )
        bytes = portable_http_bundle_zip(db, "zipviewsrc")

        auth = Facet::RBAC::AuthContext.authenticated("iam.Account.zipview",
          rbac_role([rbac_perm("create", "core.Domain"), rbac_perm("create", "core.DocType")], "zipauth_view"))
        response = post_domain_import_as(bytes, "into=zipviewtgt", auth)
        response.status_code.should eq(403)
        body_json(response)["error"].as_s.should contain("create on core.DocumentView")
      end
    end

    it "answers 403 when the caller lacks create on core.CollectionView for a bundled view" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "zipcvs")
        Facet::Mutation::Client.create(
          db, "core", "CollectionView",
          doc_id: "zipcvs.Widget.board",
          content: %({"parent_doctype": "zipcvs.Widget", "name": "Board", "config": {}}),
          meta: %({"parent_id": "zipcvs.Widget"}),
          actioner_id: "system:test",
        )
        bytes = portable_http_bundle_zip(db, "zipcvs")

        auth = Facet::RBAC::AuthContext.authenticated("iam.Account.zipcv",
          rbac_role([
            rbac_perm("create", "core.Domain"),
            rbac_perm("create", "core.DocType"),
            rbac_perm("create", "core.DocumentView"),
          ], "zipauth_collection"))
        response = post_domain_import_as(bytes, "into=zipcvtgt", auth)
        response.status_code.should eq(403)
        body_json(response)["error"].as_s.should contain("create on core.CollectionView")
      end
    end

    it "answers 403 when the caller lacks create on iam.RoleTemplate for a bundled template" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "ziptplsrc")
        template_id = "iam.RoleTemplate.zipauthtpl"
        Facet::Mutation::Client.create(
          db, "iam", "RoleTemplate",
          doc_id: template_id,
          content: %({"name": "zipauthtpl", "label": "Zip Auth", "description": "d", "permissions": [{"action": "read", "on": "ziptplsrc.Widget"}], "visible_tags": {"*.*": ["default"]}}),
          meta: %({}),
          actioner_id: "system:test",
        )
        exported = Facet::Domain::Portable::Export.call(db, "ziptplsrc")
        exported.should be_a(Facet::Domain::Portable::Export::Result)
        bytes = portable_http_zip_of(exported.as(Facet::Domain::Portable::Export::Result).bundle)
        db.exec("UPDATE projections SET deleted_at = now() WHERE id = $1", template_id)

        auth = Facet::RBAC::AuthContext.authenticated("iam.Account.ziptpl",
          rbac_role([rbac_perm("create", "core.Domain"), rbac_perm("create", "core.DocType")], "zipauth_template"))
        response = post_domain_import_as(bytes, "into=ziptpltgt", auth)
        response.status_code.should eq(403)
        body_json(response)["error"].as_s.should contain("create on iam.RoleTemplate")
      end
    end

    it "answers 403 when the caller lacks update on iam.RoleTemplate for a bundled template" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "ziptplupdsrc")
        template_id = "iam.RoleTemplate.zipupdate_tpl"
        Facet::Mutation::Client.create(
          db, "iam", "RoleTemplate",
          doc_id: template_id,
          content: %({"name": "zipupdate_tpl", "label": "Zip Update", "description": "d", "permissions": [{"action": "read", "on": "ziptplupdsrc.Widget"}], "visible_tags": {"*.*": ["default"]}}),
          meta: %({}),
          actioner_id: "system:test",
        )
        bytes = portable_http_bundle_zip(db, "ziptplupdsrc")

        auth = Facet::RBAC::AuthContext.authenticated("iam.Account.ziptplupd",
          rbac_role([
            rbac_perm("create", "core.Domain"),
            rbac_perm("create", "core.DocType"),
            rbac_perm("create", "iam.RoleTemplate"),
          ], "zipauth_template_update"))
        response = post_domain_import_as(bytes, "into=ziptplupdtgt", auth)
        response.status_code.should eq(403)
        body_json(response)["error"].as_s.should contain("update on iam.RoleTemplate")
      end
    end

    it "answers 403 when the caller is below the role-authority ceiling of a bundled template" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "zipceilsrc")
        template_id = "iam.RoleTemplate.zipceil_tpl"
        Facet::Mutation::Client.create(
          db, "iam", "RoleTemplate",
          doc_id: template_id,
          content: %({"name": "zipceil_tpl", "label": "Zip Ceil", "description": "d", "permissions": [{"action": "read", "on": "zipceilsrc.Widget"}], "visible_tags": {"*.*": ["default"]}}),
          meta: %({}),
          actioner_id: "system:test",
        )
        Facet::Mutation::Client.create(
          db, "iam", "Roles",
          doc_id: "iam.Roles.zipauth_high",
          content: %({"name": "zipauth_high", "level": 80, "template_refs": ["zipceil_tpl"]}),
          meta: %({"parent_id": "iam"}),
          actioner_id: "system",
        )
        bytes = portable_http_bundle_zip(db, "zipceilsrc")

        low_role = Facet::RBAC::ActiveRole.new(
          role_id: "zipauth_low",
          visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
          permissions: [
            rbac_perm("create", "core.Domain"),
            rbac_perm("create", "core.DocType"),
            rbac_perm("update", "iam.RoleTemplate"),
          ],
          level: 10,
        )
        auth = Facet::RBAC::AuthContext.authenticated("iam.Account.zipauthlow", low_role)
        response = post_domain_import_as(bytes, "into=zipceiltgt", auth)
        response.status_code.should eq(403)
        body_json(response)["error"].as_s.should contain("Role authority refused this write")
      end
    end

    it "answers 403 without the CSRF header" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "zipicsrf")
        bytes = portable_http_bundle_zip(db, "zipicsrf")

        response = post_domain_import(bytes, "into=zipicsrftgt", csrf: false)
        response.status_code.should eq(403)
      end
    end
  end

  describe "status route" do
    it "reports pending with a null result" do
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "zipst")
        job_id = seed_pending_domain_export(db, "zipst", "system")

        response = get_domain_status(job_id)
        response.status_code.should eq(200)
        body = body_json(response)
        body["id"].as_s.should eq(job_id)
        body["status"].as_s.should eq("pending")
        body["result"].raw.should be_nil
      end
    end

    it "answers 404 for an unknown job and for another account's job" do
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "zipst404")
        job_id = seed_pending_domain_export(db, "zipst404", "iam.Account.somebody")

        get_domain_status("01J00000000000000000000000").status_code.should eq(404)

        request = HTTP::Request.new("GET", "/Api/core/Domain/import_export/#{job_id}")
        foreign = call_api_as(request, writer_auth("iam.Account.otherbody"))
        foreign.status_code.should eq(404)
      end
    end

    it "answers 404 for a document-concern job id (kind not served here)" do
      with_db do |db|
        payload = {
          "domain"     => JSON::Any.new("core"),
          "doc_type"   => JSON::Any.new("Domain"),
          "format"     => JSON::Any.new("csv"),
          "account_id" => JSON::Any.new("system"),
          "filters"    => JSON::Any.new({} of String => JSON::Any),
        } of String => JSON::Any
        id = Facet::Util::ScriptHelpers.ulid
        Facet::Jobs::Queries.insert(db, id, Facet::Document::ExportJob::KIND, JSON.parse(payload.to_json),
          max_attempts: 1, backoff: [] of Int32, lease_ttl_s: 600)

        get_domain_status(id).status_code.should eq(404)
      end
    end

    it "surfaces a failed import's structured details and drops the expected marker" do
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "zipstfail")

        payload = {
          "bundle_artifact_id" => JSON::Any.new("01J00000000000000000000000"),
          "source_domain"      => JSON::Any.new("zipstfail"),
          "into"               => JSON::Any.new(nil),
          "merge"              => JSON::Any.new(false),
          "account_id"         => JSON::Any.new("system"),
        } of String => JSON::Any
        id = Facet::Util::ScriptHelpers.ulid
        Facet::Jobs::Queries.insert(db, id, Facet::Domain::Portable::ImportJob::KIND, JSON.parse(payload.to_json),
          max_attempts: 1, backoff: [] of Int32, lease_ttl_s: 600)

        # Claim first — write_failed keys on the claimed attempt count.
        claimed = Facet::Jobs::Queries.claim(db, "spec-worker", 600, 10)
        job = claimed.find! { |j| j.id == id }
        result = %({"expected": true, "details": [{"field": "name", "message": "must be a string", "code": "invalid_type"}]})
        Facet::Jobs::Queries.write_failed(db, id,
          error: "zipstfail.Widget: schema validation failed",
          backoff_seconds: job.backoff,
          result: JSON.parse(result))

        body = body_json(get_domain_status(id))
        body["status"].as_s.should eq("failed")
        body["error"].as_s.should contain("schema validation failed")

        # The internal marker never reaches the client; the details do.
        body["result"].raw.should be_nil
        details = body["details"].as_a
        details.size.should eq(1)
        details[0]["field"].as_s.should eq("name")
        details[0]["code"].as_s.should eq("invalid_type")
      end
    end
  end

  describe "download route" do
    it "streams the zip for a succeeded export" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "zipdl")
        job_id = seed_pending_domain_export(db, "zipdl", "system")
        run_claimed_domain_job(db, job_id)

        response = get_domain_download(job_id)
        response.status_code.should eq(200)
        response.headers["Content-Type"].should contain("application/zip")
        response.headers["Content-Disposition"].should contain("zipdl.facet-domain.zip")
        response.body[0, 4].to_slice.hexstring.should eq("504b0304")
      end
    end

    it "answers 404 for a pending job, a failed job, and an import job" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "zipdl404")

        pending_id = seed_pending_domain_export(db, "zipdl404", "system")
        get_domain_download(pending_id).status_code.should eq(404)

        # A failed export has no file.
        Facet::Jobs::Queries.write_failed(db, pending_id, error: "nope", backoff_seconds: [] of Int32)
        get_domain_download(pending_id).status_code.should eq(404)

        # An import job never carries a downloadable file.
        import_payload = {
          "bundle_artifact_id" => JSON::Any.new("01J00000000000000000000000"),
          "source_domain"      => JSON::Any.new("zipdl404"),
          "into"               => JSON::Any.new(nil),
          "merge"              => JSON::Any.new(false),
          "account_id"         => JSON::Any.new("system"),
        } of String => JSON::Any
        import_id = Facet::Util::ScriptHelpers.ulid
        Facet::Jobs::Queries.insert(db, import_id, Facet::Domain::Portable::ImportJob::KIND,
          JSON.parse(import_payload.to_json), max_attempts: 1, backoff: [] of Int32, lease_ttl_s: 600)
        get_domain_download(import_id).status_code.should eq(404)
      end
    end

    it "binds the download to the job's full caller provenance" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "zipprov")

        perms = [permission_json("read", "core.Domain"), permission_json("read", "zipprov.Widget")]
        role_id = create_test_role(db, "zipprov_owner", perms)
        other_role_id = create_test_role(db, "zipprov_other", perms)
        account_id = "iam.Account.zipprov"
        create_account_projection(db, account_id, [role_id, other_role_id])

        # Same account and role: allowed. Another role for the same account: 404.
        role_job = seed_pending_domain_export(db, "zipprov", account_id, role_id: role_id)
        run_claimed_domain_job(db, role_job)
        role_artifact_id = Facet::Jobs::Queries.find_outcome(db, role_job).not_nil!.result.not_nil!["artifact_id"].as_s
        request = HTTP::Request.new("GET", "/Api/core/Domain/import_export/#{role_job}/download")
        call_api_as(request, portable_caller_auth(db, account_id, role_id)).status_code.should eq(200)
        request = HTTP::Request.new("GET", "/Api/core/Domain/import_export/#{role_job}/download")
        call_api_as(request, portable_caller_auth(db, account_id, other_role_id)).status_code.should eq(404)

        # The generic artifact gateway never serves the job artifact: the
        # originating caller and another role for the same account both get
        # 403. Only the provenance-checked job download route streams it.
        request = HTTP::Request.new("GET", "/Api/core/artifacts/#{role_artifact_id}/download")
        call_api_as(request, portable_caller_auth(db, account_id, role_id)).status_code.should eq(403)
        request = HTTP::Request.new("GET", "/Api/core/artifacts/#{role_artifact_id}/download")
        call_api_as(request, portable_caller_auth(db, account_id, other_role_id)).status_code.should eq(403)

        # Same key: allowed. Another key for the same account and role: 404.
        key = Facet::IAM::ApiKey.generate(db, account_id, role_id, "zipprov key")
        other_key = Facet::IAM::ApiKey.generate(db, account_id, role_id, "zipprov other key")
        key_job = seed_pending_domain_export(db, "zipprov", account_id, role_id: role_id, api_key_id: key.id)
        run_claimed_domain_job(db, key_job)
        key_artifact_id = Facet::Jobs::Queries.find_outcome(db, key_job).not_nil!.result.not_nil!["artifact_id"].as_s
        request = HTTP::Request.new("GET", "/Api/core/Domain/import_export/#{key_job}/download")
        call_api_as(request, portable_caller_auth(db, account_id, role_id, api_key_id: key.id)).status_code.should eq(200)
        request = HTTP::Request.new("GET", "/Api/core/Domain/import_export/#{key_job}/download")
        call_api_as(request, portable_caller_auth(db, account_id, role_id, api_key_id: other_key.id)).status_code.should eq(404)
        request = HTTP::Request.new("GET", "/Api/core/artifacts/#{key_artifact_id}/download")
        call_api_as(request, portable_caller_auth(db, account_id, role_id, api_key_id: other_key.id)).status_code.should eq(403)

        # Same app: allowed. Another app for the same account and role: 404.
        app_id = "zipprov_app"
        other_app_id = "zipprov_other_app"
        create_portable_route_app(db, app_id, "zipprov.Widget")
        create_portable_route_app(db, other_app_id, "zipprov.Widget")
        app_job = seed_pending_domain_export(db, "zipprov", account_id, role_id: role_id, app_id: app_id)
        run_claimed_domain_job(db, app_job)
        app_artifact_id = Facet::Jobs::Queries.find_outcome(db, app_job).not_nil!.result.not_nil!["artifact_id"].as_s
        request = HTTP::Request.new("GET", "/Api/core/Domain/import_export/#{app_job}/download")
        call_api_as(request, portable_caller_auth(db, account_id, role_id, app_id: app_id)).status_code.should eq(200)
        request = HTTP::Request.new("GET", "/Api/core/Domain/import_export/#{app_job}/download")
        call_api_as(request, portable_caller_auth(db, account_id, role_id, app_id: other_app_id)).status_code.should eq(404)
        request = HTTP::Request.new("GET", "/Api/core/artifacts/#{app_artifact_id}/download")
        call_api_as(request, portable_caller_auth(db, account_id, role_id, app_id: other_app_id)).status_code.should eq(403)
      end
    end

    it "rechecks the current read permission at download time" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "zipperm")

        role_id = create_test_role(db, "zipperm_role", [permission_json("read", "core.Domain")])
        account_id = "iam.Account.zipperm"
        create_account_projection(db, account_id, [role_id])

        job_id = seed_pending_domain_export(db, "zipperm", account_id, role_id: role_id)
        run_claimed_domain_job(db, job_id)
        auth = portable_caller_auth(db, account_id, role_id)

        # The export finished while the role could read; the role then loses
        # the permission. The same caller must no longer download the file.
        db.exec("UPDATE projections SET content = jsonb_set(content, '{permissions}', '[]'::jsonb) WHERE id = $1", role_id)

        request = HTTP::Request.new("GET", "/Api/core/Domain/import_export/#{job_id}/download")
        call_api_as(request, auth).status_code.should eq(404)
      end
    end

    it "stores the authorization fingerprint and rejects the download when the policy changes" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "zipfp")

        role_id = create_test_role(db, "zipfp_role", [
          permission_json("read", "core.Domain"),
          permission_json("read", "zipfp.Widget"),
        ])
        account_id = "iam.Account.zipfp"
        create_account_projection(db, account_id, [role_id])

        job_id = seed_pending_domain_export(db, "zipfp", account_id, role_id: role_id)
        run_claimed_domain_job(db, job_id)
        outcome = Facet::Jobs::Queries.find_outcome(db, job_id).not_nil!
        outcome.result.not_nil!["authorization_fingerprint"].as_s.should_not be_empty

        request = HTTP::Request.new("GET", "/Api/core/Domain/import_export/#{job_id}/download")
        call_api_as(request, portable_caller_auth(db, account_id, role_id)).status_code.should eq(200)

        # The role keeps read on core.Domain but loses another permission: the
        # authorization binding changed, so the old artifact is no longer served.
        db.exec("UPDATE projections SET content = jsonb_set(content, '{permissions}', $2::jsonb) WHERE id = $1",
          role_id, [permission_json("read", "core.Domain")].to_json)

        request = HTTP::Request.new("GET", "/Api/core/Domain/import_export/#{job_id}/download")
        response = call_api_as(request, portable_caller_auth(db, account_id, role_id))
        response.status_code.should eq(404)
        body_json(response)["error"].as_s.should eq("Not found")
      end
    end

    it "rejects a succeeded export job result with no authorization fingerprint" do
      install_portable_enqueue_only_manager
      with_db do |db|
        portable_http_reseed_core(db)
        portable_http_seed_domain(db, "ziplegacy")
        job_id = seed_pending_domain_export(db, "ziplegacy", "system")

        claimed = Facet::Jobs::Queries.claim(db, "spec-worker", 600, 10)
        job = claimed.find! { |j| j.id == job_id }
        Facet::Jobs::Queries.write_succeeded(db, job.id,
          result: JSON.parse(%({"artifact_id": "01J00000000000000000000000", "format": "zip"})))

        get_domain_download(job_id).status_code.should eq(404)
      end
    end
  end

  describe "wait mode" do
    it "rejects a wait-mode export result with no authorization fingerprint" do
      with_fingerprintless_domain_worker do
        with_db do |db|
          portable_http_reseed_core(db)
          portable_http_seed_domain(db, "zipwaitnofp")

          response = post_domain_export("zipwaitnofp", "wait=true")
          response.status_code.should eq(404)
          body_json(response)["error"].as_s.should eq("Not found")
        end
      end
    end

    it "aborts the wait-mode stream when the role policy changes but read access remains" do
      account_id = "iam.Account.zipwaitfp"
      role_id = "iam.Roles.zipwait_fp_role"
      with_hooked_domain_worker(->(_job : Facet::Jobs::Job) {
        Facet::Database.with_db do |db|
          db.exec("UPDATE projections SET content = jsonb_set(content, '{permissions}', $2::jsonb) WHERE id = $1",
            role_id, [permission_json("read", "core.Domain")].to_json)
        end
        nil
      }) do
        with_db do |db|
          portable_http_reseed_core(db)
          portable_http_seed_domain(db, "zipwaitfp")

          create_test_role(db, "zipwait_fp_role", [
            permission_json("read", "core.Domain"),
            permission_json("read", "zipwaitfp.Widget"),
          ])
          create_account_projection(db, account_id, [role_id])
          auth = portable_caller_auth(db, account_id, role_id)

          response = post_domain_export_as("zipwaitfp", "wait=true", auth)
          response.status_code.should eq(404)
          body_json(response)["error"].as_s.should eq("Not found")
        end
      end
    end

    it "resolves to the zip bytes when a real worker finishes the export" do
      with_domain_worker do
        with_db do |db|
          portable_http_reseed_core(db)
          portable_http_seed_domain(db, "zipwait")

          response = post_domain_export("zipwait", "wait=true")
          response.status_code.should eq(200)
          response.headers["Content-Type"].should contain("application/zip")
          response.body[0, 4].to_slice.hexstring.should eq("504b0304")
        end
      end
    end

    it "resolves the caller's role when the enqueuer is a real principal" do
      # The payload's role_id is the qualified `iam.Roles` reference
      # (`CallerContext.role_reference`) — a bare name fails the
      # execution-time rebuild. The credential-less specs never stamp the
      # field, and the gate specs build their ActiveRoles in memory, so only
      # a Real principal over a seeded role exercises the stamp → rebuild seam.
      with_domain_worker do
        with_db do |db|
          portable_http_reseed_core(db)
          portable_http_seed_domain(db, "zipreal")

          Facet::Mutation::Client.create(
            db, "iam", "Roles",
            doc_id: "iam.Roles.portable_route_real",
            content: %({"name": "portable_route_real", "visible_tags": {"*.*": ["default"]}, "permissions": [{"action": "read", "on": "core.Domain"}]}),
            actioner_id: "system",
          ).should be_a(String)
          create_account_projection(db, "iam.Account.portable_real", ["iam.Roles.portable_route_real"])
          role_content = Facet::IAM::Helpers.find_role_content(db, "iam.Roles.portable_route_real").not_nil!
          auth = Facet::RBAC::AuthContext.authenticated(
            "iam.Account.portable_real",
            Facet::RBAC::ActiveRole.from_projection_content(role_content),
          )

          request = HTTP::Request.new("POST", "/Api/core/Domain/zipreal/export?wait=true",
            headers: HTTP::Headers{"X-Requested-With" => "XMLHttpRequest"})
          response = call_api_as(request, auth)

          # Wait mode streams the zip on success — a role-resolution
          # failure answers 422 with the error instead.
          response.status_code.should eq(200)
          response.headers["Content-Type"].should contain("application/zip")
        end
      end
    end

    it "streams the zip when the live principal and read permission remain valid" do
      account_id = "iam.Account.zipwaitok"
      with_hooked_domain_worker(->(_job : Facet::Jobs::Job) { nil }) do
        with_db do |db|
          portable_http_reseed_core(db)
          portable_http_seed_domain(db, "zipwaitok")

          role_id = create_test_role(db, "zipwait_ok_role", [permission_json("read", "core.Domain")])
          create_account_projection(db, account_id, [role_id])
          auth = portable_caller_auth(db, account_id, role_id)

          response = post_domain_export_as("zipwaitok", "wait=true", auth)
          response.status_code.should eq(200)
          response.headers["Content-Type"].should contain("application/zip")
          response.body[0, 4].to_slice.hexstring.should eq("504b0304")
        end
      end
    end

    it "aborts the wait-mode stream when the account is suspended" do
      account_id = "iam.Account.zipwaitacct"
      with_hooked_domain_worker(->(_job : Facet::Jobs::Job) {
        Facet::Database.with_db do |db|
          db.exec("UPDATE projections SET content = jsonb_set(content, '{status}', $2::jsonb) WHERE id = $1",
            account_id, "\"suspended\"")
        end
        nil
      }) do
        with_db do |db|
          portable_http_reseed_core(db)
          portable_http_seed_domain(db, "zipwaitacct")

          role_id = create_test_role(db, "zipwait_acct_role", [permission_json("read", "core.Domain")])
          create_account_projection(db, account_id, [role_id])
          auth = portable_caller_auth(db, account_id, role_id)

          response = post_domain_export_as("zipwaitacct", "wait=true", auth)
          response.status_code.should eq(404)
          body_json(response)["error"].as_s.should eq("Not found")
        end
      end
    end

    it "aborts the wait-mode stream when the API key is revoked" do
      account_id = "iam.Account.zipwaitkey"
      with_hooked_domain_worker(->(_job : Facet::Jobs::Job) {
        Facet::Database.with_db do |db|
          Facet::IAM::ApiKey.revoke_all_for_account(db, account_id)
        end
        nil
      }) do
        with_db do |db|
          portable_http_reseed_core(db)
          portable_http_seed_domain(db, "zipwaitkey")

          role_id = create_test_role(db, "zipwait_key_role", [permission_json("read", "core.Domain")])
          create_account_projection(db, account_id, [role_id])
          key = Facet::IAM::ApiKey.generate(db, account_id, role_id, "zipwait key")
          auth = portable_caller_auth(db, account_id, role_id, api_key_id: key.id)

          response = post_domain_export_as("zipwaitkey", "wait=true", auth)
          response.status_code.should eq(404)
          body_json(response)["error"].as_s.should eq("Not found")
        end
      end
    end

    it "aborts the wait-mode stream when the domain read permission is revoked" do
      account_id = "iam.Account.zipwaitperm"
      role_id = "iam.Roles.zipwait_perm_role"
      with_hooked_domain_worker(->(_job : Facet::Jobs::Job) {
        Facet::Database.with_db do |db|
          db.exec("UPDATE projections SET content = jsonb_set(content, '{permissions}', '[]'::jsonb) WHERE id = $1", role_id)
        end
        nil
      }) do
        with_db do |db|
          portable_http_reseed_core(db)
          portable_http_seed_domain(db, "zipwaitperm")

          create_test_role(db, "zipwait_perm_role", [permission_json("read", "core.Domain")])
          create_account_projection(db, account_id, [role_id])
          auth = portable_caller_auth(db, account_id, role_id)

          response = post_domain_export_as("zipwaitperm", "wait=true", auth)
          response.status_code.should eq(404)
          body_json(response)["error"].as_s.should eq("Not found")
        end
      end
    end
  end
end
