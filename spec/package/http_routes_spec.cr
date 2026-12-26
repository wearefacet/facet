# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "http"

require "../../src/jobs"
require "../../src/http/server"
require "../../src/package"
require "../support/http_helper"

# Specs for the marketplace-package HTTP routes: plan (dry run), install
# enqueue, upgrade enqueue, uninstall enqueue, catalog, status.
#
# The install *service* is covered by `install_spec.cr`, the upgrade and
# uninstall services by `upgrade_spec.cr` / `uninstall_spec.cr`; here the
# concern is the HTTP contract — the gates (create on `core.Domain` +
# `iam.RoleTemplate`, plus `iam.Roles` when the request ticks suggested
# roles and `app.App` when the package ships apps; the catalog and its
# readme hold the page's create `core.Domain` alone), the
# detached-signature requirement on uploads, the synchronous validations
# (unreadable archive, inconsistent package, target collisions, unknown
# roles, upload cap), the requester-scoped status route, and the job +
# artifact rows the enqueue routes stage.
#
# Tests run with `AuthHandler` disabled: `call_api` answers as system,
# and `call_api_as` pins a specific `AuthContext` for the RBAC paths.
#
# Every upload carries the detached Ed25519 signature of its exact bytes
# (the `signature` query parameter). The private half of the fixed test
# keypair lives here; the public half is the `packages.trusted_keys`
# entry in `config.test.yml` — see `signature_spec.cr`.

require "../../src/doctype/seed"
require "../../src/domain/draft"

# ── Package fixtures ──────────────────────────────────────────────────────

# Writes a minimal but complete package source tree for `pkgname 1.0.0`:
# one `pkgspec.Widget` doctype bundle, one role template, one suggested
# role, one seed row — and, when `with_app`, one app with a `dist/`.
private def pkg_http_write_source(root : String, name : String = "spec-pkg", with_app : Bool = false, version : String = "1.0.0") : Nil
  manifest = String.build do |io|
    io << "format: 1\n"
    io << "name: #{name}\n"
    io << "version: #{version}\n"
    io << "title: #{name} title\n"
    io << "summary: #{name} summary\n"
    io << "publisher: amplitude\n"
    io << "license: Apache-2.0\n"
    io << "facet: \">=0.0.0\"\n"
    io << "provides:\n"
    io << "  domains: [pkgspec]\n"
    io << "  role_templates: [spec_t]\n"
    io << "  apps: [specapp]\n" if with_app
    io << "requires:\n"
    io << "  domains: [iam]\n"
  end
  File.write(File.join(root, "package.yml"), manifest)

  bundle_dir = File.join(root, "domains", "pkgspec.facet-domain")
  Dir.mkdir_p(File.join(bundle_dir, "doctypes"))
  Dir.mkdir_p(File.join(bundle_dir, "views", "pkgspec.Widget", "document_views"))
  File.write(File.join(bundle_dir, "bundle.yml"),
    "format_version: 2\nsource_domain: pkgspec\nexported_at: \"2026-01-01T00:00:00Z\"\nfacet_version: 0.2.7\n")
  File.write(File.join(bundle_dir, "domain.yml"),
    "content:\n  description: spec package domain\n  color: \"#abc\"\nmeta: {}\n")
  File.write(File.join(bundle_dir, "doctypes", "pkgspec.Widget.yml"),
    "content:\n  doctype: Widget\n  domain: pkgspec\n  schema_version: 1\n  search: \"{{ name }}\"\n  fields:\n    name:\n      type: string\nmeta:\n  parent_id: pkgspec\n")
  File.write(File.join(bundle_dir, "views", "pkgspec.Widget", "document_views", "view.yml"),
    "content:\n  parent_doctype: pkgspec.Widget\n  kind: view\n  template:\n    layout: single\nmeta:\n  parent_id: pkgspec.Widget\n")

  Dir.mkdir_p(File.join(root, "role_templates"))
  File.write(File.join(root, "role_templates", "spec_t.yml"),
    "content:\n  name: spec_t\n  label: Spec Template\n  description: template spec_t\n  permissions:\n  - \"on\": pkgspec.Widget\n    action: read\n  visible_tags:\n    '*.*': [default]\nmeta: {}\n")

  Dir.mkdir_p(File.join(root, "roles"))
  File.write(File.join(root, "roles", "sales.yml"),
    "name: sales\nlabel: Sales role\nlevel: 20\ntemplate_refs: [spec_t]\n")

  Dir.mkdir_p(File.join(root, "seed", "pkgspec.Widget"))
  File.write(File.join(root, "seed", "pkgspec.Widget", "s1.yml"),
    "content:\n  name: Acme\nmeta: {}\n")

  return unless with_app

  app_dir = File.join(root, "apps", "specapp")
  Dir.mkdir_p(File.join(app_dir, "dist"))
  File.write(File.join(app_dir, "app.yml"),
    "name: Spec App\ngrants:\n- target: pkgspec.Widget\n  actions:\n  - name: read\n    required: true\n")
  File.write(File.join(app_dir, "dist", "index.html"), "<html></html>\n")
end

# Builds the `.facet-pkg` zip bytes for a package source tree — the
# natural way to produce a valid upload body.
private def pkg_http_zip(root : String) : Bytes
  scratch = File.join(root, "stage-#{Random::Secure.hex(4)}")
  Dir.mkdir_p(scratch)
  Facet::Package::Archive.stage(root, scratch)
  Facet::Package::Checksums.write(scratch)
  zip_path = File.tempname("spec-pkg", ".facet-pkg")
  Facet::Package::Archive.write_zip(scratch, zip_path)
  FileUtils.rm_r(scratch)
  bytes = File.read(zip_path).to_slice
  File.delete?(zip_path)
  bytes
end

# One valid upload body from a fresh temp source tree.
private def pkg_http_body(name : String = "spec-pkg", with_app : Bool = false, version : String = "1.0.0") : Bytes
  root = File.join(Dir.tempdir, "facet-pkg-spec-#{Random::Secure.hex(8)}")
  Dir.mkdir_p(root)
  begin
    pkg_http_write_source(root, name, with_app, version)
    pkg_http_zip(root)
  ensure
    FileUtils.rm_r(root)
  end
end

# A dependent-package upload body: `spec-dep 1.0.0` provides `specdep`
# and requires `pkgspec` — its role template holds a right on
# `pkgspec.Widget`, so an uninstall of the package that provides
# `pkgspec` has a dependent while this one is installed.
private def pkg_http_dependent_body(name : String = "spec-dep", domain : String = "specdep") : Bytes
  root = File.join(Dir.tempdir, "facet-pkg-spec-#{Random::Secure.hex(8)}")
  Dir.mkdir_p(root)
  begin
    manifest = String.build do |io|
      io << "format: 1\n"
      io << "name: #{name}\n"
      io << "version: 1.0.0\n"
      io << "title: #{name} title\n"
      io << "summary: #{name} summary\n"
      io << "publisher: amplitude\n"
      io << "license: Apache-2.0\n"
      io << "facet: \">=0.0.0\"\n"
      io << "provides:\n"
      io << "  domains: [#{domain}]\n"
      io << "  role_templates: [dep_t]\n"
      io << "requires:\n"
      io << "  domains: [iam, pkgspec]\n"
    end
    File.write(File.join(root, "package.yml"), manifest)

    bundle_dir = File.join(root, "domains", "#{domain}.facet-domain")
    Dir.mkdir_p(File.join(bundle_dir, "doctypes"))
    Dir.mkdir_p(File.join(bundle_dir, "views", "#{domain}.Widget", "document_views"))
    File.write(File.join(bundle_dir, "bundle.yml"),
      "format_version: 2\nsource_domain: #{domain}\nexported_at: \"2026-01-01T00:00:00Z\"\nfacet_version: 0.2.7\n")
    File.write(File.join(bundle_dir, "domain.yml"),
      "content:\n  description: spec dependent domain\n  color: \"#abc\"\nmeta: {}\n")
    File.write(File.join(bundle_dir, "doctypes", "#{domain}.Widget.yml"),
      "content:\n  doctype: Widget\n  domain: #{domain}\n  schema_version: 1\n  search: \"{{ name }}\"\n  fields:\n    name:\n      type: string\nmeta:\n  parent_id: #{domain}\n")
    File.write(File.join(bundle_dir, "views", "#{domain}.Widget", "document_views", "view.yml"),
      "content:\n  parent_doctype: #{domain}.Widget\n  kind: view\n  template:\n    layout: single\nmeta:\n  parent_id: #{domain}.Widget\n")

    Dir.mkdir_p(File.join(root, "role_templates"))
    File.write(File.join(root, "role_templates", "dep_t.yml"),
      "content:\n  name: dep_t\n  label: Dep Template\n  description: template dep_t\n  permissions:\n  - \"on\": pkgspec.Widget\n    action: read\n  visible_tags:\n    '*.*': [default]\nmeta: {}\n")

    pkg_http_zip(root)
  ensure
    FileUtils.rm_r(root)
  end
end

# The private half of the fixed test keypair (public half in
# `config.test.yml` → `packages.trusted_keys`).
PKG_HTTP_PRIVATE_KEY = <<-PEM
  -----BEGIN PRIVATE KEY-----
  MC4CAQAwBQYDK2VwBCIEIKmCTY1FfJYkKciK7zdIAwqeWY/dUUz+rlir2Di0b2Ik
  -----END PRIVATE KEY-----
  PEM

# The public half of the fixed test keypair (matches `config.test.yml`
# → `packages.trusted_keys`; the private half above).
PKG_HTTP_PUBLIC_KEY = <<-PEM
  -----BEGIN PUBLIC KEY-----
  MCowBQYDK2VwAyEAdcom5GnE22qoJ09X6vXsKuFU/Ovht/gr7E7XCAMqQq4=
  -----END PUBLIC KEY-----
  PEM

# The base64 detached signature of the given bytes — the value the
# routes' `signature` query parameter expects.
private def pkg_sign(bytes : Bytes) : String
  path = File.tempname("facet-pkg-http-spec")
  begin
    File.write(path, bytes)
    Facet::Package::Signature.sign(path, PKG_HTTP_PRIVATE_KEY)
  ensure
    File.delete?(path)
  end
end

# ── HTTP helpers ──────────────────────────────────────────────────────

# Appends the signature parameter the routes demand — URL-encoded, so
# the base64's `+` and `/` survive the query parse.
private def pkg_signed_query(bytes : Bytes, query : String = "") : String
  param = "signature=#{URI.encode_www_form(pkg_sign(bytes))}"
  query.empty? ? param : "#{query}&#{param}"
end

private def post_package_plan(bytes : Bytes, query : String = "", csrf : Bool = true) : HTTP::Client::Response
  headers = HTTP::Headers{"Content-Type" => "application/octet-stream"}
  headers["X-Requested-With"] = "XMLHttpRequest" if csrf
  suffix = pkg_signed_query(bytes, query)
  suffix = "?#{suffix}" unless suffix.empty?
  request = HTTP::Request.new("POST", "/Api/core/Package/plan#{suffix}", headers, body: bytes)
  # Raw dispatch: the csrf flag owns the header's presence, so the harness
  # default must not re-add it.
  call_api_raw(request)
end

private def post_package_install(bytes : Bytes, query : String = "", csrf : Bool = true) : HTTP::Client::Response
  headers = HTTP::Headers{"Content-Type" => "application/octet-stream"}
  headers["X-Requested-With"] = "XMLHttpRequest" if csrf
  suffix = pkg_signed_query(bytes, query)
  suffix = "?#{suffix}" unless suffix.empty?
  request = HTTP::Request.new("POST", "/Api/core/Package/install#{suffix}", headers, body: bytes)
  call_api_raw(request)
end

# A signed upload request for `call_api_as` — the query carries the
# signature of the exact body bytes.
private def pkg_signed_request(method : String, path : String, bytes : Bytes, query : String = "") : HTTP::Request
  headers = HTTP::Headers{"Content-Type" => "application/octet-stream", "X-Requested-With" => "XMLHttpRequest"}
  suffix = pkg_signed_query(bytes, query)
  suffix = "?#{suffix}" unless suffix.empty?
  HTTP::Request.new(method, "#{path}#{suffix}", headers, body: bytes)
end

private def post_json_package_install(json : String, query : String = "") : HTTP::Client::Response
  headers = HTTP::Headers{"Content-Type" => "application/json", "X-Requested-With" => "XMLHttpRequest"}
  suffix = query.empty? ? "" : "?#{query}"
  call_api_raw(HTTP::Request.new("POST", "/Api/core/Package/install#{suffix}", headers, body: json))
end

# The upgrade's registry JSON source: `{name, version}` resolves through
# the registry, so no archive upload (and no signature parameter).
private def post_json_package_upgrade(name : String, json : String, query : String = "") : HTTP::Client::Response
  headers = HTTP::Headers{"Content-Type" => "application/json", "X-Requested-With" => "XMLHttpRequest"}
  suffix = query.empty? ? "" : "?#{query}"
  call_api_raw(HTTP::Request.new("POST", "/Api/core/Package/#{name}/upgrade#{suffix}", headers, body: json))
end

private def post_package_upgrade(name : String, bytes : Bytes, query : String = "") : HTTP::Client::Response
  call_api_raw(pkg_signed_request("POST", "/Api/core/Package/#{name}/upgrade", bytes, query))
end

private def post_package_uninstall(name : String) : HTTP::Client::Response
  headers = HTTP::Headers{"X-Requested-With" => "XMLHttpRequest"}
  call_api_raw(HTTP::Request.new("POST", "/Api/core/Package/#{name}/uninstall", headers))
end

private def get_package_catalog : HTTP::Client::Response
  call_api(HTTP::Request.new("GET", "/Api/core/Package/catalog"))
end

private def get_package_readme(name : String) : HTTP::Client::Response
  call_api(HTTP::Request.new("GET", "/Api/core/Package/catalog/#{name}/readme"))
end

# ── Fake registry ─────────────────────────────────────────────────────

# The routes that hit the registry (the catalog's enriched answer, the
# readme proxy, the upgrade's JSON source) spin this in-spec HTTP server
# and point `packages.registry_url` at it. One served path → bytes; a
# path outside the map answers 404.
alias PkgHttpRegistryRoute = Tuple(Int32, Bytes)

private def start_pkg_http_registry(routes : Hash(String, Bytes)) : Int32
  ready = Channel(Int32).new
  server = HTTP::Server.new do |context|
    body = routes[context.request.path]?
    if body
      context.response.status_code = 200
      context.response.content_type = "application/octet-stream"
      context.response.write(body)
    else
      context.response.status_code = 404
      context.response.print("not found")
    end
  end
  spawn(name: "pkg-http-registry-spec") do
    address = server.bind_tcp("127.0.0.1", 0)
    ready.send(address.port)
    server.listen
  end
  ready.receive
end

# Publishes one built archive to the fake registry: the archive + its
# signature under `url_path`, and a signed index.json naming it with the
# enriched catalogue metadata the routes pass through.
private def pkg_http_publish(
  routes : Hash(String, Bytes),
  port : Int32,
  archive : Bytes,
  url_path : String,
  name : String = "spec-pkg",
  version : String = "1.0.0",
) : Nil
  digest = OpenSSL::Digest.new("SHA256")
  digest.update(archive)
  index_body = {
    "generated_at" => "2026-12-01T00:00:00Z",
    "packages"     => [
      {
        "name"       => name,
        "title"      => "Spec package",
        "summary"    => "#{name} summary",
        "publisher"  => "amplitude",
        "readme_url" => "http://127.0.0.1:#{port}#{url_path}/readme.md",
        "tags"       => ["spec", "widgets"],
        "license"    => "Apache-2.0",
        "repository" => "https://github.com/wearefacet/pkg-spec",
        "verified"   => true,
        "site"       => "amplitude.solutions",
        "content"    => {"domains" => 1, "role_templates" => 1, "apps" => 0},
        "versions"   => [
          {
            "version"      => version,
            "facet"        => ">=0.0.0",
            "sha256"       => digest.hexfinal,
            "download_url" => "http://127.0.0.1:#{port}#{url_path}",
            "date"         => "2026-12-02",
            "notes"        => "First release.",
          },
        ],
      },
    ],
  }.to_json
  routes["/index.json"] = index_body.to_slice
  routes["/index.json.sig"] = pkg_sign(index_body.to_slice).to_slice
  routes[url_path] = archive
  routes["#{url_path}.sig"] = pkg_sign(archive).to_slice
  routes["#{url_path}/readme.md"] = "# Spec package\n\nCompanies, contacts, deals.".to_slice
end

# Swaps the config singleton for one pointed at the fake registry with
# the spec keypair trusted, and restores the original after.
private def with_pkg_http_registry(registry_url : String, &)
  original = Facet::Config.instance
  Facet::Config.instance = original.with(
    packages: Facet::Config::PackagesConfig.new(
      registry_url: registry_url,
      trusted_keys: [PKG_HTTP_PUBLIC_KEY],
    ),
  )
  yield
ensure
  Facet::Config.instance = original if original
end

# Swaps the config singleton for one with no registry configured — the
# disabled-instance state (`packages.registry_url` empty) where every
# concern route answers `404` — and restores the original after.
private def without_pkg_registry(&)
  original = Facet::Config.instance
  Facet::Config.instance = original.with(
    packages: Facet::Config::PackagesConfig.new(
      trusted_keys: [PKG_HTTP_PUBLIC_KEY],
    ),
  )
  yield
ensure
  Facet::Config.instance = original if original
end

private def get_package_status(job_id : String) : HTTP::Client::Response
  call_api(HTTP::Request.new("GET", "/Api/core/Package/install/#{job_id}"))
end

# ── Auth contexts ─────────────────────────────────────────────────────────

# create core.Domain + create iam.RoleTemplate — the unconditional pair.
private def pkg_writer_auth(account_id : String = "iam.Account.pkgwriter") : Facet::RBAC::AuthContext
  perms = [
    rbac_perm("create", "core.Domain"),
    rbac_perm("create", "iam.RoleTemplate"),
  ]
  Facet::RBAC::AuthContext.authenticated(account_id, rbac_role(perms, "pkg_writer"))
end

# The writer pair minus the template create — the conditional-gate probe.
private def pkg_domain_only_auth(account_id : String = "iam.Account.pkgdomain") : Facet::RBAC::AuthContext
  Facet::RBAC::AuthContext.authenticated(account_id, rbac_role([rbac_perm("create", "core.Domain")], "pkg_domain_only"))
end

# The full pair plus create app.App — for packages that ship apps.
private def pkg_app_writer_auth(account_id : String = "iam.Account.pkgapp") : Facet::RBAC::AuthContext
  perms = [
    rbac_perm("create", "core.Domain"),
    rbac_perm("create", "iam.RoleTemplate"),
    rbac_perm("create", "app.App"),
  ]
  Facet::RBAC::AuthContext.authenticated(account_id, rbac_role(perms, "pkg_app_writer"))
end

private def pkg_viewer_auth(account_id : String = "iam.Account.pkgviewer") : Facet::RBAC::AuthContext
  Facet::RBAC::AuthContext.authenticated(account_id, rbac_role([] of Facet::RBAC::Permission, "pkg_nobody"))
end

# Installs an enqueue-only jobs manager — the routes must stage readable
# job rows without a running worker.
private def install_package_enqueue_only_manager : Facet::Jobs::Manager
  mgr = Facet::Jobs::Manager.new(handlers: {
    Facet::Package::InstallJob::KIND   => Facet::Package::InstallJob,
    Facet::Package::UpgradeJob::KIND   => Facet::Package::UpgradeJob,
    Facet::Package::UninstallJob::KIND => Facet::Package::UninstallJob,
  } of String => Facet::Jobs::Handler.class)
  Facet::Jobs::Manager.instance = mgr
  mgr
end

# Claims one row and records the outcome the way the worker does — the
# synchronous counterpart of the real worker path. The handler follows
# the row's kind: the three package job kinds share the claim queue.
private def run_claimed_package_job(db, job_id : String) : Nil
  claimed = Facet::Jobs::Queries.claim(db, "spec-worker", 600, 10)
  job = claimed.find! { |j| j.id == job_id }
  handler = case job.kind
            when Facet::Package::InstallJob::KIND   then Facet::Package::InstallJob.new
            when Facet::Package::UpgradeJob::KIND   then Facet::Package::UpgradeJob.new
            when Facet::Package::UninstallJob::KIND then Facet::Package::UninstallJob.new
            else                                         raise "unexpected job kind #{job.kind}"
            end
  result = handler.execute(job)
  case result.status
  in .succeeded?
    Facet::Jobs::Queries.write_succeeded(db, job.id, result: result.result)
  in .failed?
    Facet::Jobs::Queries.write_failed(db, job.id, error: result.error, result: result.result, backoff_seconds: job.backoff)
  end
end

# Installs the v1 fixture through the route + job path — the state every
# upgrade / uninstall example starts from.
private def pkg_http_install_v1(db) : Nil
  response = post_package_install(pkg_http_body, "roles=sales")
  response.status_code.should eq(202)
  run_claimed_package_job(db, body_json(response)["job_id"].as_s)
end

# The live view row of the fixture doctype — the surface a drift probe
# deletes.
private def pkg_http_view_id(db) : String
  db.query_one(
    "SELECT id FROM projections WHERE domain = 'core' AND doc_type = 'DocumentView' " \
    "AND deleted_at IS NULL AND content->>'parent_doctype' = 'pkgspec.Widget'",
    as: String)
end

module Facet
  module Package
    describe Routes, tags: "db" do
      before_each do
        Facet::Config.reset!
        Facet::Config.instance
        HTTPTest.init

        Facet::Jobs::Manager.reset!
        with_db(&.exec("DELETE FROM background_jobs"))
        with_db(&.exec("DELETE FROM notifications"))
      end

      describe "plan route" do
        it "answers 200 with the plan JSON" do
          with_db do |db|
            reseed_installed_package(db)

            response = post_package_plan(pkg_http_body(with_app: true))
            response.status_code.should eq(200)
            plan = body_json(response)

            plan["manifest"]["name"].as_s.should eq("spec-pkg")
            plan["manifest"]["version"].as_s.should eq("1.0.0")
            plan["domains"].as_a.size.should eq(1)
            plan["domains"][0]["provided"].as_s.should eq("pkgspec")
            plan["domains"][0]["target"].as_s.should eq("pkgspec")
            plan["doctypes"].as_a.should eq(["pkgspec.Widget"])
            plan["role_templates"].as_a.should eq(["spec_t"])
            plan["offered_roles"].as_a.should eq(["sales"])
            plan["apps"].as_a.should eq([{"slug" => "specapp", "rights" => 1}])
            plan["seed_documents"].as_i.should eq(1)
            plan["facet"].as_s.should eq(">=0.0.0")
            plan["facet_version"].as_s.should eq(FACET_VERSION)
            plan["requires_domains"].as_a.should eq(["iam"])
          end
        end

        it "answers 200 with the rename applied" do
          with_db do |db|
            reseed_installed_package(db)

            response = post_package_plan(pkg_http_body, "into=pkgspec=pkgspec2")
            response.status_code.should eq(200)
            plan = body_json(response)
            plan["domains"][0]["target"].as_s.should eq("pkgspec2")
          end
        end

        it "answers 403 without the CSRF header" do
          with_db do |db|
            reseed_installed_package(db)

            response = post_package_plan(pkg_http_body, csrf: false)
            response.status_code.should eq(403)
          end
        end

        it "answers 403 for a caller without the create keys, before reading the body" do
          with_db do |db|
            reseed_installed_package(db)

            response = call_api_as(
              pkg_signed_request("POST", "/Api/core/Package/plan", pkg_http_body),
              pkg_viewer_auth)
            response.status_code.should eq(403)
            body_json(response)["error"].as_s.should contain("create on core.Domain")
          end
        end

        it "answers 403 when the caller holds only one of the two unconditional keys" do
          with_db do |db|
            reseed_installed_package(db)

            response = call_api_as(
              pkg_signed_request("POST", "/Api/core/Package/plan", pkg_http_body),
              pkg_domain_only_auth)
            response.status_code.should eq(403)
            body_json(response)["error"].as_s.should contain("create on iam.RoleTemplate")
          end
        end

        it "answers 422 for an upload without a verifiable signature" do
          with_db do |db|
            reseed_installed_package(db)

            headers = ::HTTP::Headers{"Content-Type" => "application/octet-stream", "X-Requested-With" => "XMLHttpRequest"}
            response = call_api_raw(::HTTP::Request.new("POST", "/Api/core/Package/plan", headers, body: pkg_http_body))
            response.status_code.should eq(422)
            body_json(response)["error"].as_s.should contain("signature")
          end
        end

        it "answers 422 for a signature that does not verify" do
          with_db do |db|
            reseed_installed_package(db)

            bytes = pkg_http_body
            headers = ::HTTP::Headers{"Content-Type" => "application/octet-stream", "X-Requested-With" => "XMLHttpRequest"}
            other = pkg_sign("other bytes".to_slice)
            response = call_api_raw(::HTTP::Request.new("POST", "/Api/core/Package/plan?signature=#{URI.encode_www_form(other)}", headers, body: bytes))
            response.status_code.should eq(422)
            body_json(response)["error"].as_s.should contain("signature")
          end
        end

        it "answers 422 for an unreadable archive" do
          with_db do |db|
            reseed_installed_package(db)

            # zip magic, garbage content: the spool, the signature, and the
            # sniff pass; the read fails.
            garbage = Bytes[0x50, 0x4b, 0x03, 0x04, 0x00, 0x00]
            response = post_package_plan(garbage)
            response.status_code.should eq(422)
            body_json(response)["error"].as_s.should contain("Unreadable package")
          end
        end

        it "answers 413 once the body passes the package upload cap" do
          with_db do |db|
            reseed_installed_package(db)

            cap = Facet::Config.instance.packages.max_bytes
            # One byte past the cap: the spool drains the remainder and answers 413.
            oversized = Bytes.new(cap.to_i + 1, 0x61_u8)
            response = post_package_plan(oversized)
            response.status_code.should eq(413)
            body_json(response)["error"].as_s.should contain("maximum allowed size")
          end
        end

        it "deletes the spooled upload on the 413 answer" do
          with_db do |db|
            reseed_installed_package(db)

            before = Dir.glob(File.join(Dir.tempdir, "facet-package-upload*")).size
            cap = Facet::Config.instance.packages.max_bytes
            oversized = Bytes.new(cap.to_i * 2 + 1, 0x61_u8)
            post_package_plan(oversized).status_code.should eq(413)
            Dir.glob(File.join(Dir.tempdir, "facet-package-upload*")).size.should eq(before)
          end
        end

        it "deletes the spooled upload when the body is not a zip" do
          with_db do |db|
            reseed_installed_package(db)

            # The signature of the exact bytes verifies; the zip sniff
            # refuses — the spooled temp file must not outlive the answer.
            before = Dir.glob(File.join(Dir.tempdir, "facet-package-upload*")).size
            response = post_package_plan("this was never a zip".to_slice)
            response.status_code.should eq(422)
            body_json(response)["error"].as_s.should contain(".facet-pkg (zip)")
            Dir.glob(File.join(Dir.tempdir, "facet-package-upload*")).size.should eq(before)
          end
        end

        it "answers 422 for a target name outside the live-domain grammar" do
          with_db do |db|
            reseed_installed_package(db)

            response = post_package_plan(pkg_http_body, "into=pkgspec=Bad_Name")
            response.status_code.should eq(422)
            body_json(response)["error"].as_s.should contain("Target name")
          end
        end

        it "answers 409 when a target name a live domain already holds" do
          with_db do |db|
            reseed_installed_package(db)
            Facet::Mutation::Client.create(db, "core", "Domain",
              doc_id: "pkgspec2", content: %({"description": "already here"}), actioner_id: "system:test")

            response = post_package_plan(pkg_http_body, "into=pkgspec=pkgspec2")
            response.status_code.should eq(409)
            body_json(response)["error"].as_s.should contain("already exists")
          end
        end

        it "answers 422 for a role tick the package does not offer" do
          with_db do |db|
            reseed_installed_package(db)

            response = post_package_plan(pkg_http_body, "roles=nosuch")
            response.status_code.should eq(422)
            body_json(response)["error"].as_s.should contain("nosuch")
          end
        end

        it "answers 422 for a registry roles field that is not an array" do
          with_db do |db|
            reseed_installed_package(db)

            response = post_json_package_install(%({"name": "spec-pkg", "version": "1.0.0", "roles": "ghost"}))
            response.status_code.should eq(422)
            body_json(response)["error"].as_s.should contain("roles must be an array")
          end
        end

        it "answers 422 for a registry roles array with non-string entries" do
          with_db do |db|
            reseed_installed_package(db)

            response = post_json_package_install(%({"name": "spec-pkg", "version": "1.0.0", "roles": ["sales", 7]}))
            response.status_code.should eq(422)
            body_json(response)["error"].as_s.should contain("roles must be an array")
          end
        end

        it "answers 422 for a registry into field that is not an object" do
          with_db do |db|
            reseed_installed_package(db)

            response = post_json_package_install(%({"name": "spec-pkg", "version": "1.0.0", "into": "pkgspec=pkgspec2"}))
            response.status_code.should eq(422)
            body_json(response)["error"].as_s.should contain("into must map")
          end
        end

        it "answers 422 for an into query parameter on the JSON install path" do
          with_db do |db|
            reseed_installed_package(db)

            # The JSON body carries the options. A query form is refused,
            # never discarded — the rename must not vanish silently.
            response = post_json_package_install(
              %({"name": "spec-pkg", "version": "1.0.0"}), "into=pkgspec%3Dpkgspec2")
            response.status_code.should eq(422)
            body_json(response)["error"].as_s.should contain("'into' query parameter")
          end
        end

        it "answers 422 for a roles query parameter on the JSON install path" do
          with_db do |db|
            reseed_installed_package(db)

            response = post_json_package_install(
              %({"name": "spec-pkg", "version": "1.0.0"}), "roles=sales")
            response.status_code.should eq(422)
            body_json(response)["error"].as_s.should contain("'roles' query parameter")
          end
        end

        it "answers 403 naming the app grant when the package ships apps and the caller cannot create them" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)

            response = call_api_as(
              pkg_signed_request("POST", "/Api/core/Package/install", pkg_http_body(with_app: true)),
              pkg_writer_auth)
            response.status_code.should eq(403)
            body_json(response)["error"].as_s.should contain("create on app.App")
          end
        end

        it "answers 403 naming the level gap when the caller ticks a role above their level" do
          with_db do |db|
            reseed_installed_package(db)

            # The fixture's suggested role `sales` sits at level 20; a
            # level-10 caller with the gate pair — and the create on
            # `iam.Roles` the ticked roles demand — may not tick it.
            perms = [
              rbac_perm("create", "core.Domain"),
              rbac_perm("create", "iam.RoleTemplate"),
              rbac_perm("create", "iam.Roles"),
            ]
            role = Facet::RBAC::ActiveRole.new(
              role_id: "pkg_low_level",
              visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
              permissions: perms,
              level: 10,
            )
            auth = Facet::RBAC::AuthContext.authenticated("iam.Account.pkglow", role)

            response = call_api_as(
              pkg_signed_request("POST", "/Api/core/Package/plan", pkg_http_body, "roles=sales"),
              auth)
            response.status_code.should eq(403)
            body_json(response)["error"].as_s.should contain("above the caller level")
          end
        end

        it "answers 403 when the caller ticks roles without create on iam.Roles" do
          with_db do |db|
            reseed_installed_package(db)

            # The gate pair, but not the create on `iam.Roles` the ticked
            # suggested roles demand: the tick is the trigger, so the
            # same request without it answers 200.
            response = call_api_as(
              pkg_signed_request("POST", "/Api/core/Package/plan", pkg_http_body, "roles=sales"),
              pkg_writer_auth)
            response.status_code.should eq(403)
            body_json(response)["error"].as_s.should contain("create on iam.Roles")

            plain = call_api_as(
              pkg_signed_request("POST", "/Api/core/Package/plan", pkg_http_body),
              pkg_writer_auth)
            plain.status_code.should eq(200)
          end
        end

        it "answers 422 for an inconsistent package (seed of an undeclared doctype)" do
          with_db do |db|
            reseed_installed_package(db)

            bytes = begin
              root = File.join(Dir.tempdir, "facet-pkg-spec-#{Random::Secure.hex(8)}")
              Dir.mkdir_p(root)
              begin
                pkg_http_write_source(root)
                Dir.mkdir_p(File.join(root, "seed", "pkgspec.Nosuch"))
                File.write(File.join(root, "seed", "pkgspec.Nosuch", "n.yml"), "content:\n  name: x\nmeta: {}\n")
                pkg_http_zip(root)
              ensure
                FileUtils.rm_r(root)
              end
            end

            response = post_package_plan(bytes)
            response.status_code.should eq(422)
            body_json(response)["error"].as_s.should contain("not self-consistent")
          end
        end
      end

      describe "install enqueue route" do
        it "answers 202, stages the artifact, and stages a pending job" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)

            response = post_package_install(pkg_http_body, "roles=sales")
            response.status_code.should eq(202)
            body = body_json(response)
            job_id = body["job_id"].as_s
            body["package"].as_s.should eq("spec-pkg")
            body["version"].as_s.should eq("1.0.0")
            body["status_url"].as_s.should eq("/Api/core/Package/install/#{job_id}")

            row = Facet::Jobs::Queries.find(db, job_id).not_nil!
            row.kind.should eq("package_install")
            row.payload["package_name"].as_s.should eq("spec-pkg")
            row.payload["account_id"].as_s.should eq("system")
            row.payload["roles"].as_a.map(&.as_s).should eq(["sales"])
            row.payload["into"].as_h.should be_empty
            row.max_attempts.should eq(1)

            artifact_id = row.payload["package_artifact_id"].as_s
            artifact = Facet::Artifact::Store.find_artifact(db, artifact_id).not_nil!
            artifact.filename.should eq("spec-pkg-1.0.0.facet-pkg")

            status, lease = db.query_one(
              "SELECT status, lease_ttl_s FROM background_jobs WHERE id = $1", job_id,
              as: {String, Int32?},
            )
            status.should eq("pending")
            lease.should eq(3600)
          end
        end

        it "answers 403 without the CSRF header and stages nothing" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)

            response = post_package_install(pkg_http_body, csrf: false)
            response.status_code.should eq(403)
            with_db { |conn| conn.query_one("SELECT COUNT(*) FROM background_jobs", as: Int64).should eq(0) }
          end
        end

        it "answers 409 on a target collision and never enqueues" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)
            Facet::Mutation::Client.create(db, "core", "Domain",
              doc_id: "pkgspec2", content: %({"description": "already here"}), actioner_id: "system:test")

            response = post_package_install(pkg_http_body, "into=pkgspec=pkgspec2")
            response.status_code.should eq(409)
            with_db { |conn| conn.query_one("SELECT COUNT(*) FROM background_jobs", as: Int64).should eq(0) }
          end
        end

        it "answers 422 on a hand-authored template collision and never enqueues" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)
            Facet::Document::Create.call(db, "iam", "RoleTemplate", %({
              "name": "spec_t",
              "label": "hand made",
              "description": "hand-authored",
              "permissions": [{"action": "read", "on": "core.Domain"}]
            }), Facet::RBAC::AuthContext.system).should be_a(Facet::Document::Create::Result)

            response = post_package_install(pkg_http_body)
            response.status_code.should eq(422)
            body_json(response)["error"].as_s.should contain("hand-authored")
            with_db { |conn| conn.query_one("SELECT COUNT(*) FROM background_jobs WHERE kind = 'package_install'", as: Int64).should eq(0) }
          end
        end

        it "answers 403 when the package ships apps and the caller cannot create them" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)

            response = call_api_as(
              pkg_signed_request("POST", "/Api/core/Package/install", pkg_http_body(with_app: true)),
              pkg_writer_auth)
            response.status_code.should eq(403)
          end
        end

        it "answers 202 when the package ships apps and the caller holds all three keys" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)

            response = call_api_as(
              pkg_signed_request("POST", "/Api/core/Package/install", pkg_http_body(with_app: true)),
              pkg_app_writer_auth)
            response.status_code.should eq(202)
          end
        end

        it "answers 403 when the caller ticks roles without create on iam.Roles, and stages no job" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)

            response = call_api_as(
              pkg_signed_request("POST", "/Api/core/Package/install", pkg_http_body, "roles=sales"),
              pkg_writer_auth)
            response.status_code.should eq(403)
            body_json(response)["error"].as_s.should contain("create on iam.Roles")
            with_db { |conn| conn.query_one("SELECT COUNT(*) FROM background_jobs", as: Int64).should eq(0) }

            # The same caller without the tick installs: the gate follows
            # the request's suggested roles, not the route.
            plain = call_api_as(
              pkg_signed_request("POST", "/Api/core/Package/install", pkg_http_body),
              pkg_writer_auth)
            plain.status_code.should eq(202)
          end
        end

        it "answers 404 for a JSON body while no registry is configured" do
          install_package_enqueue_only_manager
          without_pkg_registry do
            with_db do |db|
              reseed_installed_package(db)

              response = post_json_package_install(%({"name": "spec-pkg", "version": "1.0.0"}))
              response.status_code.should eq(404)
              body_json(response)["error"].as_s.should eq("Not found")
            end
          end
        end
      end

      describe "catalog route" do
        it "answers 404 while no registry is configured" do
          without_pkg_registry do
            with_db do |db|
              reseed_installed_package(db)

              response = get_package_catalog
              response.status_code.should eq(404)
              body_json(response)["error"].as_s.should eq("Not found")
            end
          end
        end

        it "answers 403 for a caller without the create keys" do
          with_db do |db|
            reseed_installed_package(db)

            # The feature gate reads first, so the URL must name a
            # configured registry for the RBAC pre-gate to answer. The
            # refusal fires before any fetch, so a dead host is enough.
            with_pkg_http_registry("http://registry.test") do
              response = call_api_as(
                ::HTTP::Request.new("GET", "/Api/core/Package/catalog"),
                pkg_viewer_auth)
              response.status_code.should eq(403)
            end
          end
        end

        it "answers for a caller holding only the create on core.Domain the page demands" do
          with_db do |db|
            reseed_installed_package(db)

            # The `/Configure/packages` section guard holds create
            # `core.Domain` alone; the browse route must not demand more
            # of the caller than the page that opens it.
            routes = {} of String => Bytes
            port = start_pkg_http_registry(routes)
            pkg_http_publish(routes, port, pkg_http_body, "/spec-pkg-1.0.0.facet-pkg")

            with_pkg_http_registry("http://127.0.0.1:#{port}") do
              response = call_api_as(
                ::HTTP::Request.new("GET", "/Api/core/Package/catalog"),
                pkg_domain_only_auth)
              response.status_code.should eq(200)
              body_json(response)["enabled"].as_bool.should be_true
              body_json(response)["packages"].as_a.size.should eq(1)
            end
          end
        end

        it "passes the enriched catalogue fields and the installed state through" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)

            routes = {} of String => Bytes
            port = start_pkg_http_registry(routes)
            pkg_http_publish(routes, port, pkg_http_body, "/spec-pkg-1.0.0.facet-pkg")

            # Install first: the catalog marks the entry with the record's
            # version and status.
            response = post_package_install(pkg_http_body, "roles=sales")
            run_claimed_package_job(db, body_json(response)["job_id"].as_s)

            with_pkg_http_registry("http://127.0.0.1:#{port}") do
              catalog = body_json(get_package_catalog)
              catalog["enabled"].as_bool.should be_true
              entry = catalog["packages"][0]
              entry["name"].as_s.should eq("spec-pkg")
              entry["tags"].as_a.map(&.as_s).should eq(["spec", "widgets"])
              entry["license"].as_s.should eq("Apache-2.0")
              entry["repository"].as_s.should eq("https://github.com/wearefacet/pkg-spec")
              entry["verified"].as_bool.should be_true
              entry["site"].as_s.should eq("amplitude.solutions")
              entry["content"]["domains"].as_i.should eq(1)
              entry["content"]["role_templates"].as_i.should eq(1)
              entry["content"]["apps"].as_i.should eq(0)
              entry["versions"].as_a[0].as_s.should eq("1.0.0")
              release = entry["releases"][0]
              release["version"].as_s.should eq("1.0.0")
              release["date"].as_s.should eq("2026-12-02")
              release["notes"].as_s.should eq("First release.")
              entry["installed_version"].as_s.should eq("1.0.0")
              entry["installed_status"].as_s.should eq("installed")
            end
          end
        end
      end

      describe "catalog readme route" do
        it "proxies the registry's readme as markdown" do
          with_db do |db|
            reseed_installed_package(db)

            routes = {} of String => Bytes
            port = start_pkg_http_registry(routes)
            pkg_http_publish(routes, port, pkg_http_body, "/spec-pkg-1.0.0.facet-pkg")

            with_pkg_http_registry("http://127.0.0.1:#{port}") do
              response = get_package_readme("spec-pkg")
              response.status_code.should eq(200)
              response.headers["Content-Type"].should contain("text/markdown")
              response.body.should contain("# Spec package")
            end
          end
        end

        it "answers 404 for a package outside the index" do
          with_db do |db|
            reseed_installed_package(db)

            routes = {} of String => Bytes
            port = start_pkg_http_registry(routes)
            pkg_http_publish(routes, port, pkg_http_body, "/spec-pkg-1.0.0.facet-pkg")

            with_pkg_http_registry("http://127.0.0.1:#{port}") do
              get_package_readme("nosuch").status_code.should eq(404)
            end
          end
        end

        it "answers 404 while no registry is configured" do
          without_pkg_registry do
            with_db do |db|
              reseed_installed_package(db)

              response = get_package_readme("spec-pkg")
              response.status_code.should eq(404)
              body_json(response)["error"].as_s.should eq("Not found")
            end
          end
        end

        it "answers past the gate for a caller holding only the create on core.Domain the page demands" do
          with_db do |db|
            reseed_installed_package(db)

            # The readme proxies for the detail page under the same
            # section guard: the domain-only caller passes the gate, and
            # the proxied readme answers.
            routes = {} of String => Bytes
            port = start_pkg_http_registry(routes)
            pkg_http_publish(routes, port, pkg_http_body, "/spec-pkg-1.0.0.facet-pkg")

            with_pkg_http_registry("http://127.0.0.1:#{port}") do
              response = call_api_as(
                ::HTTP::Request.new("GET", "/Api/core/Package/catalog/spec-pkg/readme"),
                pkg_domain_only_auth)
              response.status_code.should eq(200)
              response.body.should contain("# Spec package")
            end
          end
        end
      end

      describe "job execution" do
        it "installs the package, records the InstalledPackage row, and reports the counters" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)

            response = post_package_install(pkg_http_body, "roles=sales")
            job_id = body_json(response)["job_id"].as_s
            run_claimed_package_job(db, job_id)

            outcome = Facet::Jobs::Queries.find_outcome(db, job_id).not_nil!
            outcome.status.should eq("succeeded")
            result = outcome.result.not_nil!
            result["name"].as_s.should eq("spec-pkg")
            result["domains"].as_a[0]["target"].as_s.should eq("pkgspec")
            result["role_templates_created"].as_i.should eq(1)
            result["roles_created"].as_i.should eq(1)
            result["seed_documents_created"].as_i.should eq(1)

            Facet::Util::Projections.exists?(db, "core", "Domain", "pkgspec").should be_true
            record = db.query_one?(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'InstalledPackage' " \
              "AND id = 'core.InstalledPackage.spec-pkg' AND deleted_at IS NULL",
              as: JSON::Any)
            record.should_not be_nil
            record.not_nil!["package_version"].as_s.should eq("1.0.0")
            record.not_nil!["installed_by"].as_s.should eq("system")

            # The status route surfaces the report (no `expected` marker).
            status_body = body_json(get_package_status(job_id))
            status_body["status"].as_s.should eq("succeeded")
            status_body["result"]["name"].as_s.should eq("spec-pkg")
            status_body["details"].raw.should be_nil
          end
        end

        it "surfaces a failed execution's refusal and drops the expected marker" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)

            # A stored package whose verify fails at execution time: the
            # facet range names a version no build satisfies.
            bytes = begin
              root = File.join(Dir.tempdir, "facet-pkg-spec-#{Random::Secure.hex(8)}")
              Dir.mkdir_p(root)
              begin
                pkg_http_write_source(root)
                manifest = File.join(root, "package.yml")
                content = File.read(manifest).sub("facet: \">=0.0.0\"", "facet: \">=99.0.0\"")
                File.write(manifest, content)
                pkg_http_zip(root)
              ensure
                FileUtils.rm_r(root)
              end
            end
            artifact = Facet::ImportExport::Artifacts.put(db, IO::Memory.new(bytes),
              "spec-pkg-1.0.0.facet-pkg", "application/zip")

            payload = {
              "package_artifact_id" => JSON::Any.new(artifact.artifact_id),
              "package_name"        => JSON::Any.new("spec-pkg"),
              "package_version"     => JSON::Any.new("1.0.0"),
              "into"                => JSON.parse(%({})),
              "roles"               => JSON.parse(%([])),
              "account_id"          => JSON::Any.new("system"),
            } of String => JSON::Any
            id = Facet::Util::ScriptHelpers.ulid
            Facet::Jobs::Queries.insert(db, id, Facet::Package::InstallJob::KIND, JSON.parse(payload.to_json),
              max_attempts: 1, backoff: [] of Int32, lease_ttl_s: 600)

            run_claimed_package_job(db, id)

            outcome = Facet::Jobs::Queries.find_outcome(db, id).not_nil!
            outcome.status.should eq("failed")
            outcome.error.not_nil!.should contain("Facet")

            # Nothing landed.
            Facet::Util::Projections.exists?(db, "core", "Domain", "pkgspec").should be_false

            status_body = body_json(get_package_status(id))
            status_body["status"].as_s.should eq("failed")
            status_body["result"].raw.should be_nil
            status_body["error"].as_s.should contain("Facet")
          end
        end

        it "fails the install job with the roles gate when the rebuilt caller cannot create iam.Roles" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)

            # A live role the job's rebuilt context elects: the writer
            # pair without the create on `iam.Roles` the ticked roles
            # demand. The route would refuse at the door; the direct row
            # exercises the execution-time re-run.
            Facet::Document::Create.call(db, "iam", "Roles", %({
              "name": "pkg_gate_role",
              "level": 100,
              "description": "package job gate role",
              "permissions": [
                {"action": "create", "on": "core.Domain"},
                {"action": "create", "on": "iam.RoleTemplate"}
              ]
            }), Facet::RBAC::AuthContext.system).should be_a(Facet::Document::Create::Result)
            create_account_projection(db, "iam.Account.pkggate", ["iam.Roles.pkg_gate_role"])

            artifact = Facet::ImportExport::Artifacts.put(db, IO::Memory.new(pkg_http_body),
              "spec-pkg-1.0.0.facet-pkg", "application/zip")

            payload = {
              "package_artifact_id" => JSON::Any.new(artifact.artifact_id),
              "package_name"        => JSON::Any.new("spec-pkg"),
              "package_version"     => JSON::Any.new("1.0.0"),
              "into"                => JSON.parse(%({})),
              "roles"               => JSON.parse(%(["sales"])),
              "account_id"          => JSON::Any.new("iam.Account.pkggate"),
              "role_id"             => JSON::Any.new("iam.Roles.pkg_gate_role"),
            } of String => JSON::Any
            id = Facet::Util::ScriptHelpers.ulid
            Facet::Jobs::Queries.insert(db, id, Facet::Package::InstallJob::KIND, JSON.parse(payload.to_json),
              max_attempts: 1, backoff: [] of Int32, lease_ttl_s: 600)

            run_claimed_package_job(db, id)

            outcome = Facet::Jobs::Queries.find_outcome(db, id).not_nil!
            outcome.status.should eq("failed")
            outcome.error.not_nil!.should contain("missing create on iam.Roles")

            # Nothing landed.
            Facet::Util::Projections.exists?(db, "core", "Domain", "pkgspec").should be_false

            status_body = body_json(call_api_as(
              ::HTTP::Request.new("GET", "/Api/core/Package/install/#{id}"),
              Facet::RBAC::AuthContext.authenticated("iam.Account.pkggate", rbac_role([] of Facet::RBAC::Permission, "pkg_gate_viewer"))))
            status_body["status"].as_s.should eq("failed")
            status_body["error"].as_s.should contain("iam.Roles")
          end
        end
      end

      describe "status route" do
        it "reports pending with a null result" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)

            response = post_package_install(pkg_http_body)
            job_id = body_json(response)["job_id"].as_s

            body = body_json(get_package_status(job_id))
            body["id"].as_s.should eq(job_id)
            body["status"].as_s.should eq("pending")
            body["result"].raw.should be_nil
          end
        end

        it "answers 404 for an unknown job, another account's job, and a foreign kind" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)

            get_package_status("01J00000000000000000000000").status_code.should eq(404)

            response = post_package_install(pkg_http_body)
            job_id = body_json(response)["job_id"].as_s
            foreign = ::HTTP::Request.new("GET", "/Api/core/Package/install/#{job_id}")
            call_api_as(foreign, pkg_viewer_auth("iam.Account.otherbody")).status_code.should eq(404)

            # A domain-import job id does not answer here either.
            payload = {
              "bundle_artifact_id" => JSON::Any.new("01J00000000000000000000000"),
              "source_domain"      => JSON::Any.new("core"),
              "into"               => JSON::Any.new(nil),
              "merge"              => JSON::Any.new(false),
              "account_id"         => JSON::Any.new("system"),
            } of String => JSON::Any
            import_id = Facet::Util::ScriptHelpers.ulid
            Facet::Jobs::Queries.insert(db, import_id, Facet::Domain::Portable::ImportJob::KIND,
              JSON.parse(payload.to_json), max_attempts: 1, backoff: [] of Int32, lease_ttl_s: 600)
            get_package_status(import_id).status_code.should eq(404)
          end
        end
      end

      describe "upgrade route" do
        it "answers 200 with the plan on dry_run and 202 with a staged job without it" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)
            pkg_http_install_v1(db)

            v2 = pkg_http_body(version: "2.0.0")

            dry = post_package_upgrade("spec-pkg", v2, "dry_run=true")
            dry.status_code.should eq(200)
            plan = body_json(dry)
            plan["installed_version"].as_s.should eq("1.0.0")
            plan["target_version"].as_s.should eq("2.0.0")
            plan["drift"].as_a.should be_empty

            # The same bytes re-signed for the second upload — each body
            # travels with the signature of its exact bytes.
            response = post_package_upgrade("spec-pkg", pkg_http_body(version: "2.0.0"))
            response.status_code.should eq(202)
            body = body_json(response)
            job_id = body["job_id"].as_s
            body["package"].as_s.should eq("spec-pkg")
            body["version"].as_s.should eq("2.0.0")

            row = Facet::Jobs::Queries.find(db, job_id).not_nil!
            row.kind.should eq("package_upgrade")
            row.payload["package_name"].as_s.should eq("spec-pkg")
            row.payload["allow_partial"].as_bool.should be_false

            # The status route serves the upgrade job too.
            status = body_json(get_package_status(job_id))
            status["status"].as_s.should eq("pending")
          end
        end

        it "answers 409 on a drifted surface without allow_partial, and 202 with it" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)
            pkg_http_install_v1(db)

            view_id = pkg_http_view_id(db)
            Facet::Document::Delete.call(db, "core", "DocumentView", view_id,
              Facet::RBAC::AuthContext.system, actioner_id: "system:test")

            response = post_package_upgrade("spec-pkg", pkg_http_body(version: "2.0.0"))
            response.status_code.should eq(409)
            error = body_json(response)["error"].as_s
            error.should contain("customized")
            # The refusal enumerates the drifted surface (kind, id, state).
            error.should contain("document_view #{view_id} (deleted)")
            with_db { |conn| conn.query_one("SELECT COUNT(*) FROM background_jobs WHERE kind = 'package_upgrade'", as: Int64).should eq(0) }

            partial = post_package_upgrade("spec-pkg", pkg_http_body(version: "2.0.0"), "allow_partial=true")
            partial.status_code.should eq(202)
          end
        end

        it "answers 422 when the archive does not match the route's package name" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)
            pkg_http_install_v1(db)

            response = post_package_upgrade("other-pkg", pkg_http_body(version: "2.0.0"))
            response.status_code.should eq(422)
            body_json(response)["error"].as_s.should contain("other-pkg")
          end
        end

        it "answers 422 when a template the release adds collides with a hand-authored row" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)
            pkg_http_install_v1(db)

            # The 2.0.0 release adds a second template; a hand-authored row
            # already holds the name. The row was never a package surface,
            # so the drift list cannot name it — the plan refuses instead.
            Facet::Document::Create.call(db, "iam", "RoleTemplate", %({
              "name": "fresh_t",
              "label": "hand made",
              "description": "hand-authored",
              "permissions": [{"action": "read", "on": "core.Domain"}]
            }), Facet::RBAC::AuthContext.system).should be_a(Facet::Document::Create::Result)

            bytes = begin
              root = File.join(Dir.tempdir, "facet-pkg-spec-#{Random::Secure.hex(8)}")
              Dir.mkdir_p(root)
              begin
                pkg_http_write_source(root, "spec-pkg", version: "2.0.0")
                File.write(File.join(root, "role_templates", "fresh_t.yml"),
                  "content:\n  name: fresh_t\n  label: Fresh Template\n  description: template fresh_t\n  permissions:\n  - \"on\": pkgspec.Widget\n    action: read\n  visible_tags:\n    '*.*': [default]\nmeta: {}\n")
                manifest_path = File.join(root, "package.yml")
                File.write(manifest_path, File.read(manifest_path).gsub(
                  "role_templates: [spec_t]", "role_templates: [spec_t, fresh_t]"))
                pkg_http_zip(root)
              ensure
                FileUtils.rm_r(root)
              end
            end

            response = post_package_upgrade("spec-pkg", bytes)
            response.status_code.should eq(422)
            body_json(response)["error"].as_s.should contain("hand-authored")
            with_db { |conn| conn.query_one("SELECT COUNT(*) FROM background_jobs WHERE kind = 'package_upgrade'", as: Int64).should eq(0) }
          end
        end

        it "resolves the JSON registry source: 202 on dry_run and enqueue" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)
            pkg_http_install_v1(db)

            routes = {} of String => Bytes
            port = start_pkg_http_registry(routes)
            pkg_http_publish(routes, port, pkg_http_body(version: "2.0.0"),
              "/spec-pkg-2.0.0.facet-pkg", version: "2.0.0")

            with_pkg_http_registry("http://127.0.0.1:#{port}") do
              dry = post_json_package_upgrade("spec-pkg", %({"name": "spec-pkg", "version": "2.0.0"}), "dry_run=true")
              dry.status_code.should eq(200)
              plan = body_json(dry)
              plan["installed_version"].as_s.should eq("1.0.0")
              plan["target_version"].as_s.should eq("2.0.0")

              response = post_json_package_upgrade("spec-pkg", %({"name": "spec-pkg", "version": "2.0.0"}))
              response.status_code.should eq(202)
              body = body_json(response)
              body["package"].as_s.should eq("spec-pkg")
              body["version"].as_s.should eq("2.0.0")

              row = Facet::Jobs::Queries.find(db, body["job_id"].as_s).not_nil!
              row.kind.should eq("package_upgrade")
              row.payload["package_version"].as_s.should eq("2.0.0")
            end
          end
        end

        it "refuses a JSON body naming another package" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)
            pkg_http_install_v1(db)

            routes = {} of String => Bytes
            port = start_pkg_http_registry(routes)
            pkg_http_publish(routes, port, pkg_http_body(version: "2.0.0"),
              "/spec-pkg-2.0.0.facet-pkg", version: "2.0.0")

            with_pkg_http_registry("http://127.0.0.1:#{port}") do
              response = post_json_package_upgrade("spec-pkg", %({"name": "other-pkg", "version": "2.0.0"}))
              response.status_code.should eq(422)
              body_json(response)["error"].as_s.should contain("other-pkg")
            end
          end
        end

        it "executes the upgrade job: the record lands 2.0.0" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)
            pkg_http_install_v1(db)

            response = post_package_upgrade("spec-pkg", pkg_http_body(version: "2.0.0"))
            job_id = body_json(response)["job_id"].as_s
            run_claimed_package_job(db, job_id)

            outcome = Facet::Jobs::Queries.find_outcome(db, job_id).not_nil!
            outcome.status.should eq("succeeded")
            result = outcome.result.not_nil!
            result["status"].as_s.should eq("installed")

            record = with_db do |conn|
              conn.query_one(
                "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'InstalledPackage' " \
                "AND id = 'core.InstalledPackage.spec-pkg' AND deleted_at IS NULL",
                as: JSON::Any)
            end
            record["package_version"].as_s.should eq("2.0.0")
            record["status"].as_s.should eq("installed")

            status = body_json(get_package_status(job_id))
            status["status"].as_s.should eq("succeeded")
            status["result"]["status"].as_s.should eq("installed")
          end
        end

        it "executes the partial upgrade job: the record lands partially_upgraded" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)
            pkg_http_install_v1(db)

            view_id = pkg_http_view_id(db)
            Facet::Document::Delete.call(db, "core", "DocumentView", view_id,
              Facet::RBAC::AuthContext.system, actioner_id: "system:test")

            response = post_package_upgrade("spec-pkg", pkg_http_body(version: "2.0.0"), "allow_partial=true")
            job_id = body_json(response)["job_id"].as_s
            run_claimed_package_job(db, job_id)

            outcome = Facet::Jobs::Queries.find_outcome(db, job_id).not_nil!
            outcome.status.should eq("succeeded")
            result = outcome.result.not_nil!
            result["status"].as_s.should eq("partially_upgraded")
            result["skipped_surfaces"].as_i.should eq(1)
          end
        end

        it "answers 403 when the caller holds create but not update on an existing surface" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)
            pkg_http_install_v1(db)

            response = call_api_as(
              pkg_signed_request("POST", "/Api/core/Package/spec-pkg/upgrade", pkg_http_body(version: "2.0.0")),
              pkg_writer_auth)
            response.status_code.should eq(403)
            body_json(response)["error"].as_s.should contain("update on core.Domain")
            with_db { |conn| conn.query_one("SELECT COUNT(*) FROM background_jobs WHERE kind = 'package_upgrade'", as: Int64).should eq(0) }
          end
        end

        it "answers 403 when the caller lacks update on an existing role template" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)
            pkg_http_install_v1(db)

            perms = [rbac_perm("update", "core.Domain"), rbac_perm("create", "iam.RoleTemplate")]
            auth = Facet::RBAC::AuthContext.authenticated("iam.Account.pkgtempl",
              rbac_role(perms, "pkg_template_writer"))

            response = call_api_as(
              pkg_signed_request("POST", "/Api/core/Package/spec-pkg/upgrade", pkg_http_body(version: "2.0.0")),
              auth)
            response.status_code.should eq(403)
            body_json(response)["error"].as_s.should contain("update on iam.RoleTemplate")
            with_db { |conn| conn.query_one("SELECT COUNT(*) FROM background_jobs WHERE kind = 'package_upgrade'", as: Int64).should eq(0) }
          end
        end

        it "answers 403 when the caller lacks update on the packaged doctype surfaces" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)
            pkg_http_install_v1(db)

            perms = [rbac_perm("update", "core.Domain"), rbac_perm("update", "iam.RoleTemplate")]
            auth = Facet::RBAC::AuthContext.authenticated("iam.Account.pkgdoctype",
              rbac_role(perms, "pkg_doctype_writer"))

            response = call_api_as(
              pkg_signed_request("POST", "/Api/core/Package/spec-pkg/upgrade", pkg_http_body(version: "2.0.0")),
              auth)
            response.status_code.should eq(403)
            body_json(response)["error"].as_s.should contain("update on core.DocType")
            with_db { |conn| conn.query_one("SELECT COUNT(*) FROM background_jobs WHERE kind = 'package_upgrade'", as: Int64).should eq(0) }
          end
        end

        it "allows an upgrade by a caller holding update on the existing surfaces" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)
            pkg_http_install_v1(db)

            Facet::Document::Create.call(db, "iam", "Roles", %({
              "name": "pkg_upgrader",
              "level": 100,
              "description": "package upgrade role",
              "permissions": [
                {"action": "update", "on": "core.Domain"},
                {"action": "update", "on": "iam.RoleTemplate"},
                {"action": "update", "on": "core.DocType"},
                {"action": "update", "on": "core.DocumentView"}
              ]
            }), Facet::RBAC::AuthContext.system).should be_a(Facet::Document::Create::Result)
            create_account_projection(db, "iam.Account.pkgupgrader", ["iam.Roles.pkg_upgrader"])

            perms = [
              rbac_perm("update", "core.Domain"),
              rbac_perm("update", "iam.RoleTemplate"),
              rbac_perm("update", "core.DocType"),
              rbac_perm("update", "core.DocumentView"),
            ]
            role = Facet::RBAC::ActiveRole.new(
              role_id: "pkg_upgrader",
              visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
              permissions: perms,
              level: 100,
            )
            auth = Facet::RBAC::AuthContext.authenticated("iam.Account.pkgupgrader", role)

            response = call_api_as(
              pkg_signed_request("POST", "/Api/core/Package/spec-pkg/upgrade", pkg_http_body(version: "2.0.0")),
              auth)
            response.status_code.should eq(202)
            job_id = body_json(response)["job_id"].as_s
            run_claimed_package_job(db, job_id)

            outcome = Facet::Jobs::Queries.find_outcome(db, job_id).not_nil!
            outcome.status.should eq("succeeded")
            outcome.result.not_nil!["status"].as_s.should eq("installed")
          end
        end

        it "fails the upgrade job when the rebuilt caller lacks update on an existing surface" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)
            pkg_http_install_v1(db)

            Facet::Document::Create.call(db, "iam", "Roles", %({
              "name": "pkg_upgrade_create_only",
              "level": 100,
              "description": "package upgrade create-only role",
              "permissions": [
                {"action": "create", "on": "core.Domain"},
                {"action": "create", "on": "iam.RoleTemplate"}
              ]
            }), Facet::RBAC::AuthContext.system).should be_a(Facet::Document::Create::Result)
            create_account_projection(db, "iam.Account.pkggrade", ["iam.Roles.pkg_upgrade_create_only"])

            artifact = Facet::ImportExport::Artifacts.put(db, IO::Memory.new(pkg_http_body(version: "2.0.0")),
              "spec-pkg-2.0.0.facet-pkg", "application/zip")
            payload = {
              "package_artifact_id" => JSON::Any.new(artifact.artifact_id),
              "package_name"        => JSON::Any.new("spec-pkg"),
              "package_version"     => JSON::Any.new("2.0.0"),
              "allow_partial"       => JSON::Any.new(false),
              "account_id"          => JSON::Any.new("iam.Account.pkggrade"),
              "role_id"             => JSON::Any.new("iam.Roles.pkg_upgrade_create_only"),
            } of String => JSON::Any
            id = Facet::Util::ScriptHelpers.ulid
            Facet::Jobs::Queries.insert(db, id, Facet::Package::UpgradeJob::KIND, JSON.parse(payload.to_json),
              max_attempts: 1, backoff: [] of Int32, lease_ttl_s: 600)

            run_claimed_package_job(db, id)

            outcome = Facet::Jobs::Queries.find_outcome(db, id).not_nil!
            outcome.status.should eq("failed")
            outcome.error.not_nil!.should contain("missing update on core.Domain")

            record = db.query_one(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'InstalledPackage' " \
              "AND id = 'core.InstalledPackage.spec-pkg' AND deleted_at IS NULL",
              as: JSON::Any)
            record["package_version"].as_s.should eq("1.0.0")
          end
        end
      end

      describe "uninstall route" do
        it "answers 202, stages the job, and the job tears the package down" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)
            pkg_http_install_v1(db)

            response = post_package_uninstall("spec-pkg")
            response.status_code.should eq(202)
            body = body_json(response)
            job_id = body["job_id"].as_s
            body["package"].as_s.should eq("spec-pkg")

            row = Facet::Jobs::Queries.find(db, job_id).not_nil!
            row.kind.should eq("package_uninstall")
            row.payload["package_name"].as_s.should eq("spec-pkg")

            run_claimed_package_job(db, job_id)
            outcome = Facet::Jobs::Queries.find_outcome(db, job_id).not_nil!
            outcome.status.should eq("succeeded")
            result = outcome.result.not_nil!
            result["domains_dropped"].as_i.should eq(1)

            record = db.query_one(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'InstalledPackage' " \
              "AND id = 'core.InstalledPackage.spec-pkg' AND deleted_at IS NULL",
              as: JSON::Any)
            record["status"].as_s.should eq("uninstalled")

            status = body_json(get_package_status(job_id))
            status["status"].as_s.should eq("succeeded")
          end
        end

        it "answers 404 for an unknown package" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)

            post_package_uninstall("nosuch").status_code.should eq(404)
          end
        end

        it "answers 409 while a draft branched from a package domain is open and never enqueues" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)
            pkg_http_install_v1(db)

            Facet::Domain::Draft.create_from(db, "pkgspec", "system:test").should be_a(Facet::Domain::Draft::Result)

            response = post_package_uninstall("spec-pkg")
            response.status_code.should eq(409)
            body_json(response)["error"].as_s.should contain("draft branched")
            with_db { |conn| conn.query_one("SELECT COUNT(*) FROM background_jobs WHERE kind = 'package_uninstall'", as: Int64).should eq(0) }
          end
        end

        it "answers 409 for an already-uninstalled package" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)
            pkg_http_install_v1(db)

            first = post_package_uninstall("spec-pkg")
            run_claimed_package_job(db, body_json(first)["job_id"].as_s)

            post_package_uninstall("spec-pkg").status_code.should eq(409)
          end
        end

        it "answers 409 while another installed package requires a provided domain, and enqueues once it is gone" do
          install_package_enqueue_only_manager
          with_db do |db|
            reseed_installed_package(db)
            pkg_http_install_v1(db)

            # The dependent installs through the same route + job path:
            # it provides its own domain and requires `pkgspec`, with a
            # template right on `pkgspec.Widget`.
            dependent = post_package_install(pkg_http_dependent_body)
            dependent.status_code.should eq(202)
            run_claimed_package_job(db, body_json(dependent)["job_id"].as_s)

            # The dependents preflight refuses at the door — no job row.
            response = post_package_uninstall("spec-pkg")
            response.status_code.should eq(409)
            body_json(response)["error"].as_s.should contain("spec-dep")
            body_json(response)["error"].as_s.should contain("pkgspec")
            with_db { |conn| conn.query_one("SELECT COUNT(*) FROM background_jobs WHERE kind = 'package_uninstall'", as: Int64).should eq(0) }

            # The dependent uninstalls first; the route then enqueues the
            # teardown and the job runs it.
            gone = post_package_uninstall("spec-dep")
            gone.status_code.should eq(202)
            run_claimed_package_job(db, body_json(gone)["job_id"].as_s)

            second = post_package_uninstall("spec-pkg")
            second.status_code.should eq(202)
            run_claimed_package_job(db, body_json(second)["job_id"].as_s)

            record = db.query_one(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'InstalledPackage' " \
              "AND id = 'core.InstalledPackage.spec-pkg' AND deleted_at IS NULL",
              as: JSON::Any)
            record["status"].as_s.should eq("uninstalled")
          end
        end
      end
    end
  end
end
