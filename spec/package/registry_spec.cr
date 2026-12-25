# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "http"
require "json"
require "openssl"

require "../../src/package"

# Specs for `Package::Registry` — the signed static index and the package
# download (plan §4.5). The specs serve `index.json`, its detached
# signature, and a package archive from an in-spec `HTTP::Server`, so the
# transport, the sha256 check, and both signature checks run for real
# without touching a network.
#
# The index and the archive are signed with the same fixed test keypair
# the signature specs use (public half in `config.test.yml`).

require "./signature_spec"

PKG_REG_PRIVATE_KEY = PKG_SIG_PRIVATE_KEY

# One served path → (status, body). A path outside the map answers 404.
alias PkgRegRoute = Tuple(Int32, Bytes)

# Spins the fake registry on 127.0.0.1 and returns its port. The server
# dies with the spec process — one per example keeps routes isolated.
def start_pkg_registry(routes : Hash(String, Bytes)) : Int32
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
  spawn(name: "pkg-registry-spec") do
    address = server.bind_tcp("127.0.0.1", 0)
    ready.send(address.port)
    server.listen
  end
  ready.receive
end

def pkg_reg_sign(path : String) : String
  Facet::Package::Signature.sign(path, PKG_REG_PRIVATE_KEY)
end

# Writes bytes to a temp file, signs it, and returns the base64 signature.
def pkg_reg_sign_bytes(bytes : Bytes) : String
  path = File.tempname("pkg-reg-spec")
  begin
    File.write(path, bytes)
    pkg_reg_sign(path)
  ensure
    File.delete?(path)
  end
end

# Builds a valid registry index JSON body with one package entry and the
# sha256 of the given archive bytes.
def pkg_reg_index(archive_bytes : Bytes, download_url : String, name : String = "crm") : String
  digest = OpenSSL::Digest.new("SHA256")
  digest.update(archive_bytes)
  {
    "generated_at" => "2026-12-01T00:00:00Z",
    "packages"     => [
      {
        "name"       => name,
        "title"      => "CRM for B2B",
        "summary"    => "Companies, contacts, deals.",
        "publisher"  => "amplitude",
        "readme_url" => "#{download_url}/readme.md",
        "versions"   => [
          {
            "version"      => "1.2.0",
            "facet"        => ">=0.0.0",
            "sha256"       => digest.hexfinal,
            "download_url" => download_url,
          },
        ],
      },
    ],
  }.to_json
end

# Swaps the config singleton for one pointed at the fake registry, and
# restores the original after. Each response family has its own cap.
def with_pkg_registry(
  registry_url : String,
  max_bytes : Int64? = nil,
  index_max_bytes : Int64 = 4_194_304_i64,
  signature_max_bytes : Int64 = 65_536_i64,
  readme_max_bytes : Int64 = 1_048_576_i64,
  &
)
  original = Facet::Config.instance
  packages_config = Facet::Config::PackagesConfig.new(
    registry_url: registry_url,
    trusted_keys: [PKG_SIG_PUBLIC_KEY],
    max_bytes: max_bytes || 262_144_000_i64,
    registry_index_max_bytes: index_max_bytes,
    registry_signature_max_bytes: signature_max_bytes,
    registry_readme_max_bytes: readme_max_bytes,
  )
  Facet::Config.instance = original.with(packages: packages_config)
  yield
ensure
  Facet::Config.instance = original if original
end

describe Facet::Package::Registry do
  describe "fetch_index" do
    it "fetches and verifies indexes and refuses invalid, unsigned, malformed, oversized, unreachable or unconfigured registries" do
      # fetches and verifies the index
      archive = "fake archive bytes".to_slice
      index_body = pkg_reg_index(archive, "http://127.0.0.1:1/crm-1.2.0.facet-pkg")
      sig = pkg_reg_sign_bytes(index_body.to_slice)
      port = start_pkg_registry({
        "/index.json"     => index_body.to_slice,
        "/index.json.sig" => sig.to_slice,
      })

      with_pkg_registry("http://127.0.0.1:#{port}") do
        index = Facet::Package::Registry.fetch_index
        index.packages.size.should eq(1)
        entry = index.packages.first
        entry.name.should eq("crm")
        entry.title.should eq("CRM for B2B")
        entry.versions.size.should eq(1)
        entry.versions.first.version.should eq("1.2.0")
        entry.versions.first.facet.should eq(">=0.0.0")
      end

      # refuses an index whose signature does not verify
      archive = "fake archive bytes".to_slice
      index_body = pkg_reg_index(archive, "http://127.0.0.1:1/crm-1.2.0.facet-pkg")
      other_body = index_body.sub("CRM for B2B", "TAMPERED")
      sig = pkg_reg_sign_bytes(other_body.to_slice)
      port = start_pkg_registry({
        "/index.json"     => index_body.to_slice,
        "/index.json.sig" => sig.to_slice,
      })

      with_pkg_registry("http://127.0.0.1:#{port}") do
        ex = expect_raises(Facet::Package::Registry::Error) do
          Facet::Package::Registry.fetch_index
        end
        ex.status.should eq(502)
        ex.message.not_nil!.should contain("signature")
      end

      # refuses an unsigned index
      index_body = pkg_reg_index("x".to_slice, "http://127.0.0.1:1/x.facet-pkg")
      port = start_pkg_registry({
        "/index.json"     => index_body.to_slice,
        "/index.json.sig" => "not a signature".to_slice,
      })

      with_pkg_registry("http://127.0.0.1:#{port}") do
        ex = expect_raises(Facet::Package::Registry::Error) do
          Facet::Package::Registry.fetch_index
        end
        ex.status.should eq(502)
      end

      # refuses a malformed index even under a valid signature
      body = %({"packages": "not an array"}).to_slice
      sig = pkg_reg_sign_bytes(body)
      port = start_pkg_registry({
        "/index.json"     => body,
        "/index.json.sig" => sig.to_slice,
      })

      with_pkg_registry("http://127.0.0.1:#{port}") do
        ex = expect_raises(Facet::Package::Registry::Error) do
          Facet::Package::Registry.fetch_index
        end
        ex.status.should eq(502)
      end

      # refuses an index over its own cap and removes the spool
      archive = "fake archive bytes".to_slice
      index_body = pkg_reg_index(archive, "http://127.0.0.1:1/crm-1.2.0.facet-pkg")
      sig = pkg_reg_sign_bytes(index_body.to_slice)
      port = start_pkg_registry({
        "/index.json"     => index_body.to_slice,
        "/index.json.sig" => sig.to_slice,
      })

      with_pkg_registry("http://127.0.0.1:#{port}", index_max_bytes: 32_i64) do
        ex = expect_raises(Facet::Package::Registry::Error) do
          Facet::Package::Registry.fetch_index
        end
        ex.status.should eq(502)
        ex.message.not_nil!.should contain("size cap")
      end
      Dir.glob(File.join(Dir.tempdir, "facet-registry-index*")).should be_empty

      # refuses an unreachable registry
      with_pkg_registry("http://127.0.0.1:1") do
        ex = expect_raises(Facet::Package::Registry::Error) do
          Facet::Package::Registry.fetch_index
        end
        ex.status.should eq(502)
      end

      # refuses a 404 on the index
      port = start_pkg_registry({} of String => Bytes)

      with_pkg_registry("http://127.0.0.1:#{port}") do
        ex = expect_raises(Facet::Package::Registry::Error) do
          Facet::Package::Registry.fetch_index
        end
        ex.status.should eq(502)
      end

      # refuses to run when no registry is configured
      with_pkg_registry("") do
        ex = expect_raises(Facet::Package::Registry::Error) do
          Facet::Package::Registry.fetch_index
        end
        ex.status.should eq(422)
        ex.message.not_nil!.should contain("registry_url")
      end
    end
  end

  describe "fetch_package" do
    it "downloads and verifies packages and refuses bad digests, caps, signatures and unknown packages or versions" do
      # downloads, verifies sha256 and signature, and spools the bytes
      archive = "real package bytes".to_slice
      url_path = "/packages/crm-1.2.0.facet-pkg"
      routes = {} of String => Bytes
      port = start_pkg_registry(routes)

      index_body = pkg_reg_index(archive, "http://127.0.0.1:#{port}#{url_path}")
      routes["/index.json"] = index_body.to_slice
      routes["/index.json.sig"] = pkg_reg_sign_bytes(index_body.to_slice).to_slice
      routes[url_path] = archive
      routes["#{url_path}.sig"] = pkg_reg_sign_bytes(archive).to_slice

      with_pkg_registry("http://127.0.0.1:#{port}") do
        path = Facet::Package::Registry.fetch_package("crm", "1.2.0")
        begin
          File.read(path).to_slice.should eq(archive)
        ensure
          File.delete?(path)
        end
      end

      # downloads a valid archive across several chunks
      archive = Bytes.new(200_000, 0x61_u8)
      url_path = "/packages/crm-1.2.0.facet-pkg"
      routes = {} of String => Bytes
      port = start_pkg_registry(routes)

      index_body = pkg_reg_index(archive, "http://127.0.0.1:#{port}#{url_path}")
      routes["/index.json"] = index_body.to_slice
      routes["/index.json.sig"] = pkg_reg_sign_bytes(index_body.to_slice).to_slice
      routes[url_path] = archive
      routes["#{url_path}.sig"] = pkg_reg_sign_bytes(archive).to_slice

      with_pkg_registry("http://127.0.0.1:#{port}") do
        path = Facet::Package::Registry.fetch_package("crm", "1.2.0")
        begin
          File.size(path).should eq(archive.size)
          File.read(path).to_slice.should eq(archive)
        ensure
          File.delete?(path)
        end
      end

      # refuses bytes whose sha256 does not match the index
      archive = "real package bytes".to_slice
      tampered = "tampered package bytes".to_slice
      url_path = "/packages/crm-1.2.0.facet-pkg"
      routes = {} of String => Bytes
      port = start_pkg_registry(routes)

      index_body = pkg_reg_index(archive, "http://127.0.0.1:#{port}#{url_path}")
      routes["/index.json"] = index_body.to_slice
      routes["/index.json.sig"] = pkg_reg_sign_bytes(index_body.to_slice).to_slice
      routes[url_path] = tampered
      routes["#{url_path}.sig"] = pkg_reg_sign_bytes(tampered).to_slice

      with_pkg_registry("http://127.0.0.1:#{port}") do
        ex = expect_raises(Facet::Package::Registry::Error) do
          Facet::Package::Registry.fetch_package("crm", "1.2.0")
        end
        ex.status.should eq(502)
        ex.message.not_nil!.should contain("sha256")
      end

      # refuses a download that exceeds packages.max_bytes
      url_path = "/packages/crm-1.2.0.facet-pkg"
      routes = {} of String => Bytes
      port = start_pkg_registry(routes)

      # The index (about 400 bytes) stays under the 1024-byte cap; the
      # archive does not — the download is cut off mid-transfer, before
      # the sha256 check ever runs.
      index_body = pkg_reg_index("real package bytes".to_slice, "http://127.0.0.1:#{port}#{url_path}")
      routes["/index.json"] = index_body.to_slice
      routes["/index.json.sig"] = pkg_reg_sign_bytes(index_body.to_slice).to_slice
      routes[url_path] = ("x" * 4096).to_slice
      routes["#{url_path}.sig"] = pkg_reg_sign_bytes(("x" * 4096).to_slice).to_slice

      with_pkg_registry("http://127.0.0.1:#{port}", max_bytes: 1024) do
        ex = expect_raises(Facet::Package::Registry::Error) do
          Facet::Package::Registry.fetch_package("crm", "1.2.0")
        end
        ex.status.should eq(502)
        ex.message.not_nil!.should contain("size cap")
      end
      Dir.glob(File.join(Dir.tempdir, "facet-package-registry*")).should be_empty

      # refuses an oversized package signature and removes the archive
      archive = "real package bytes".to_slice
      url_path = "/packages/crm-1.2.0.facet-pkg"
      routes = {} of String => Bytes
      port = start_pkg_registry(routes)

      index_body = pkg_reg_index(archive, "http://127.0.0.1:#{port}#{url_path}")
      routes["/index.json"] = index_body.to_slice
      routes["/index.json.sig"] = pkg_reg_sign_bytes(index_body.to_slice).to_slice
      routes[url_path] = archive
      routes["#{url_path}.sig"] = ("x" * 256).to_slice

      with_pkg_registry("http://127.0.0.1:#{port}", signature_max_bytes: 128_i64) do
        ex = expect_raises(Facet::Package::Registry::Error) do
          Facet::Package::Registry.fetch_package("crm", "1.2.0")
        end
        ex.status.should eq(502)
        ex.message.not_nil!.should contain("size cap")
      end
      Dir.glob(File.join(Dir.tempdir, "facet-package-registry*")).should be_empty
      Dir.glob(File.join(Dir.tempdir, "facet-registry-index*")).should be_empty

      # refuses an archive whose own signature does not verify
      archive = "real package bytes".to_slice
      url_path = "/packages/crm-1.2.0.facet-pkg"
      routes = {} of String => Bytes
      port = start_pkg_registry(routes)

      index_body = pkg_reg_index(archive, "http://127.0.0.1:#{port}#{url_path}")
      routes["/index.json"] = index_body.to_slice
      routes["/index.json.sig"] = pkg_reg_sign_bytes(index_body.to_slice).to_slice
      routes[url_path] = archive
      routes["#{url_path}.sig"] = "garbage".to_slice

      with_pkg_registry("http://127.0.0.1:#{port}") do
        ex = expect_raises(Facet::Package::Registry::Error) do
          Facet::Package::Registry.fetch_package("crm", "1.2.0")
        end
        ex.status.should eq(502)
        ex.message.not_nil!.should contain("signature")
      end
      # The caller never held the spooled path, so the refused archive's
      # temp file must not survive the failure.
      Dir.glob(File.join(Dir.tempdir, "facet-package-registry*")).should be_empty

      # answers 404 for an unknown package name
      archive = "real package bytes".to_slice
      index_body = pkg_reg_index(archive, "http://127.0.0.1:9/x.facet-pkg")
      index_sig = pkg_reg_sign_bytes(index_body.to_slice)
      port = start_pkg_registry({
        "/index.json"     => index_body.to_slice,
        "/index.json.sig" => index_sig.to_slice,
      })

      with_pkg_registry("http://127.0.0.1:#{port}") do
        ex = expect_raises(Facet::Package::Registry::Error) do
          Facet::Package::Registry.fetch_package("nosuch", "1.2.0")
        end
        ex.status.should eq(404)
      end

      # answers 404 for an unknown version
      archive = "real package bytes".to_slice
      index_body = pkg_reg_index(archive, "http://127.0.0.1:9/x.facet-pkg")
      index_sig = pkg_reg_sign_bytes(index_body.to_slice)
      port = start_pkg_registry({
        "/index.json"     => index_body.to_slice,
        "/index.json.sig" => index_sig.to_slice,
      })

      with_pkg_registry("http://127.0.0.1:#{port}") do
        ex = expect_raises(Facet::Package::Registry::Error) do
          Facet::Package::Registry.fetch_package("crm", "9.9.9")
        end
        ex.status.should eq(404)
      end
    end
  end

  describe "index entry metadata" do
    it "parses catalogue metadata, defaults optional fields and drops malformed content" do
      # parses the optional catalogue fields and per-version date/notes
      archive = "fake archive bytes".to_slice
      digest = OpenSSL::Digest.new("SHA256")
      digest.update(archive)
      index_body = {
        "generated_at" => "2026-12-01T00:00:00Z",
        "packages"     => [
          {
            "name"       => "crm",
            "title"      => "CRM for B2B",
            "summary"    => "Companies, contacts, deals.",
            "publisher"  => "amplitude",
            "readme_url" => "http://127.0.0.1:1/readme.md",
            "tags"       => ["crm", "sales"],
            "license"    => "Apache-2.0",
            "repository" => "https://github.com/wearefacet/pkg-crm",
            "verified"   => true,
            "site"       => "amplitude.solutions",
            "content"    => {"domains" => 1, "role_templates" => 3, "apps" => 2},
            "versions"   => [
              {
                "version"      => "1.2.0",
                "facet"        => ">=0.0.0",
                "sha256"       => digest.hexfinal,
                "download_url" => "http://127.0.0.1:1/crm-1.2.0.facet-pkg",
                "date"         => "2026-12-02",
                "notes"        => "Deal forecasting fields.",
              },
            ],
          },
        ],
      }.to_json
      sig = pkg_reg_sign_bytes(index_body.to_slice)
      port = start_pkg_registry({
        "/index.json"     => index_body.to_slice,
        "/index.json.sig" => sig.to_slice,
      })

      with_pkg_registry("http://127.0.0.1:#{port}") do
        entry = Facet::Package::Registry.fetch_index.packages.first
        entry.tags.should eq(["crm", "sales"])
        entry.license.should eq("Apache-2.0")
        entry.repository.should eq("https://github.com/wearefacet/pkg-crm")
        entry.verified.should be_true
        entry.site.should eq("amplitude.solutions")
        content = entry.content.not_nil!
        content.domains.should eq(1)
        content.role_templates.should eq(3)
        content.apps.should eq(2)
        entry.versions.first.date.should eq("2026-12-02")
        entry.versions.first.notes.should eq("Deal forecasting fields.")
      end

      # defaults the optional fields when the index does not carry them
      archive = "fake archive bytes".to_slice
      index_body = pkg_reg_index(archive, "http://127.0.0.1:1/crm-1.2.0.facet-pkg")
      sig = pkg_reg_sign_bytes(index_body.to_slice)
      port = start_pkg_registry({
        "/index.json"     => index_body.to_slice,
        "/index.json.sig" => sig.to_slice,
      })

      with_pkg_registry("http://127.0.0.1:#{port}") do
        entry = Facet::Package::Registry.fetch_index.packages.first
        entry.tags.should be_empty
        entry.license.should be_empty
        entry.repository.should be_empty
        entry.verified.should be_false
        entry.site.should be_empty
        entry.content.should be_nil
        entry.versions.first.date.should be_empty
        entry.versions.first.notes.should be_empty
      end

      # drops a malformed content object instead of refusing the index
      archive = "fake archive bytes".to_slice
      index_body = pkg_reg_index(archive, "http://127.0.0.1:1/crm-1.2.0.facet-pkg")
      # Splice a partial content object into the entry JSON: a shape the
      # reader cannot complete is a hidden field, not a broken index.
      head = index_body.sub("\"versions\"", "\"content\": {\"domains\": 1}, \"versions\"")
      sig = pkg_reg_sign_bytes(head.to_slice)
      port = start_pkg_registry({
        "/index.json"     => head.to_slice,
        "/index.json.sig" => sig.to_slice,
      })

      with_pkg_registry("http://127.0.0.1:#{port}") do
        entry = Facet::Package::Registry.fetch_index.packages.first
        entry.content.should be_nil
      end
    end
  end

  describe "transport policy" do
    it "requires https except for loopback hosts" do
      # A non-loopback plain-http registry is refused before any request.
      with_pkg_registry("http://registry.example.com") do
        ex = expect_raises(Facet::Package::Registry::Error) do
          Facet::Package::Registry.fetch_index
        end
        ex.status.should eq(502)
        ex.message.not_nil!.should contain("https")
      end

      # Loopback http is allowed so local registries and specs work.
      port = start_pkg_registry({} of String => Bytes)
      with_pkg_registry("http://127.0.0.1:#{port}") do
        # The request reaches the server and fails on the 404, not transport.
        ex = expect_raises(Facet::Package::Registry::Error) do
          Facet::Package::Registry.fetch_index
        end
        ex.message.not_nil!.should_not contain("must use https")
      end
    end
  end

  describe "fetch_readme" do
    it "fetches readmes and refuses oversized, unknown or upstream-failed readmes" do
      # fetches the entry's readme server-side
      archive = "fake archive bytes".to_slice
      url_path = "/packages/crm-1.2.0.facet-pkg"
      routes = {} of String => Bytes
      port = start_pkg_registry(routes)

      index_body = pkg_reg_index(archive, "http://127.0.0.1:#{port}#{url_path}")
      routes["/index.json"] = index_body.to_slice
      routes["/index.json.sig"] = pkg_reg_sign_bytes(index_body.to_slice).to_slice
      routes["#{url_path}/readme.md"] = "# CRM for B2B\n\nCompanies, contacts, deals.".to_slice

      with_pkg_registry("http://127.0.0.1:#{port}") do
        # pkg_reg_index points readme_url at "#{download_url}/readme.md".
        Facet::Package::Registry.fetch_readme("crm").should contain("# CRM for B2B")
      end

      # refuses a README over its own cap
      archive = "fake archive bytes".to_slice
      url_path = "/packages/crm-1.2.0.facet-pkg"
      routes = {} of String => Bytes
      port = start_pkg_registry(routes)

      index_body = pkg_reg_index(archive, "http://127.0.0.1:#{port}#{url_path}")
      routes["/index.json"] = index_body.to_slice
      routes["/index.json.sig"] = pkg_reg_sign_bytes(index_body.to_slice).to_slice
      routes["#{url_path}/readme.md"] = ("x" * 256).to_slice

      with_pkg_registry("http://127.0.0.1:#{port}", readme_max_bytes: 16_i64) do
        ex = expect_raises(Facet::Package::Registry::Error) do
          Facet::Package::Registry.fetch_readme("crm")
        end
        ex.status.should eq(502)
        ex.message.not_nil!.should contain("size cap")
      end

      # answers 404 for an unknown package
      archive = "fake archive bytes".to_slice
      index_body = pkg_reg_index(archive, "http://127.0.0.1:1/crm-1.2.0.facet-pkg")
      index_sig = pkg_reg_sign_bytes(index_body.to_slice)
      port = start_pkg_registry({
        "/index.json"     => index_body.to_slice,
        "/index.json.sig" => index_sig.to_slice,
      })

      with_pkg_registry("http://127.0.0.1:#{port}") do
        ex = expect_raises(Facet::Package::Registry::Error) do
          Facet::Package::Registry.fetch_readme("nosuch")
        end
        ex.status.should eq(404)
      end

      # answers 502 when the readme fetch fails upstream
      archive = "fake archive bytes".to_slice
      index_body = pkg_reg_index(archive, "http://127.0.0.1:1/crm-1.2.0.facet-pkg")
      index_sig = pkg_reg_sign_bytes(index_body.to_slice)
      port = start_pkg_registry({
        "/index.json"     => index_body.to_slice,
        "/index.json.sig" => index_sig.to_slice,
      })

      with_pkg_registry("http://127.0.0.1:#{port}") do
        ex = expect_raises(Facet::Package::Registry::Error) do
          Facet::Package::Registry.fetch_readme("crm")
        end
        ex.status.should eq(502)
      end
    end
  end
end
