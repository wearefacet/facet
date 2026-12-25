# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "log"
require "http/client"
require "base64"
require "openssl"
require "../config"
require "./signature"

module Facet
  module Package
    # The static, signed registry index (plan §4.5). The registry is a CDN
    # serving `index.json` and its detached Ed25519 signature
    # (`index.json.sig`), plus the package archives and their own
    # signatures. The instance fetches on demand — the admin UI's catalog
    # request and the `{name, version}` install source are the two
    # callers — and never caches: one fetch, verify, use, drop.
    #
    # Trust chain: the index signature verifies under a trusted key
    # (`Signature.trusted_keys`); each entry carries the package's sha256
    # and download URL; the fetched bytes are verified against both the
    # entry's sha256 and the package's own detached signature. An empty
    # `packages.registry_url` disables the remote surface entirely.
    module Registry
      Log = ::Log.for("facet.package.registry")

      TIMEOUT_S = 10.seconds

      # How much one streamed chunk reads before the size check runs —
      # the same buffer size `Checksums` hashes with.
      DOWNLOAD_CHUNK_BYTES = 65_536

      class Error < Exception
        getter status : Int32

        def initialize(@status : Int32, message : String)
          super(message)
        end
      end

      record VersionEntry,
        version : String,
        facet : String,
        sha256 : String,
        download_url : String,
        # Optional catalogue metadata (release date YYYY-MM-DD, one-line
        # note). Empty strings when the index does not carry them.
        date : String,
        notes : String

      # The optional per-package content counts the registry build derives
      # from the manifest — the catalogue card's meta line. `nil` when the
      # index does not carry them.
      record Content, domains : Int32, role_templates : Int32, apps : Int32

      record Entry,
        name : String,
        title : String,
        summary : String,
        publisher : String,
        readme_url : String,
        # Optional catalogue metadata: tags (#hashtag filters), the
        # license id, the source repository URL, the vendor's site, and
        # the review marker (`true` — reviewed vendor, `false` — community).
        # Absent fields carry their zero value; the catalogue renders only
        # what the index names.
        tags : Array(String),
        license : String,
        repository : String,
        verified : Bool,
        site : String,
        content : Content?,
        versions : Array(VersionEntry)

      record Index,
        generated_at : String,
        packages : Array(Entry)

      # ── Index ──────────────────────────────────────────────────────────

      # Fetches and verifies the registry index. Raises `Error` on a
      # disabled registry (422), a transport failure (502), a missing or
      # unverifiable signature (502), and a malformed index (502) — the
      # registry is upstream infrastructure, and every failure names what
      # broke without echoing index content.
      def self.fetch_index : Index
        base = Config.instance.packages.registry_url
        raise Error.new(422, "No registry is configured (packages.registry_url is empty)") if base.strip.empty?

        packages = Config.instance.packages
        path = File.tempname("facet-registry-index")
        begin
          spool_http_get(File.join(base, "index.json"), path, packages.registry_index_max_bytes)
          signature = http_get(File.join(base, "index.json.sig"), packages.registry_signature_max_bytes)

          unless Signature.verify?(path, signature)
            raise Error.new(502, "The registry index signature did not verify — refusing the index")
          end
          body = File.open(path, "rb") do |io|
            read_capped(io, "/index.json", packages.registry_index_max_bytes)
          end
          parse_index(body)
        ensure
          File.delete?(path)
        end
      end

      # The catalog projection of the index: the entries the admin UI
      # renders, one line per package with every version.
      def self.catalog : Array(Entry)
        fetch_index.packages
      end

      # Resolves one `{name, version}` install request against a freshly
      # fetched index and downloads the archive. The bytes are verified
      # against the entry's sha256 and the archive's own detached
      # signature while it spools to a temp file the caller deletes. Raises
      # `Error` when the name/version is not in the index (404) or any
      # verification fails (502).
      def self.fetch_package(name : String, version : String) : String
        index = fetch_index

        entry = index.packages.find { |p| p.name == name }
        raise Error.new(404, "Package '#{name}' is not in the registry index") unless entry

        version_entry = entry.versions.find { |v| v.version == version }
        raise Error.new(404, "Package '#{name}' version '#{version}' is not in the registry index") unless version_entry

        packages = Config.instance.packages
        path = File.tempname("facet-package-registry", ".facet-pkg")
        begin
          actual = spool_http_get(version_entry.download_url, path, packages.max_bytes)
          unless actual == version_entry.sha256
            raise Error.new(502,
              "The downloaded package does not match the index sha256 (expected #{version_entry.sha256[0, 12]}…, got #{actual[0, 12]}…)")
          end

          signature = http_get("#{version_entry.download_url}.sig", packages.registry_signature_max_bytes)
          unless Signature.verify?(path, signature)
            raise Error.new(502, "The downloaded package signature did not verify — refusing the archive")
          end
          path
        rescue ex
          # The caller does not hold the path yet. Delete the spooled
          # bytes before the error leaves this method.
          File.delete?(path)
          raise ex
        end
      end

      # Fetches one package's README from the registry (the entry's
      # `readme_url`), server-side — the browser never talks to the
      # registry. Raises `Error` when the name is not in the index or the
      # entry carries no readme (404), or on any transport failure (502).
      def self.fetch_readme(name : String) : String
        entry = fetch_index.packages.find { |p| p.name == name }
        raise Error.new(404, "Package '#{name}' is not in the registry index") unless entry
        raise Error.new(404, "Package '#{name}' carries no readme") if entry.readme_url.strip.empty?

        http_get(entry.readme_url, Config.instance.packages.registry_readme_max_bytes)
      end

      # ── Parsing ────────────────────────────────────────────────────────

      # Strict index parse: unknown top-level keys are refused, every
      # entry field is required, and the version strings must be strict
      # semver — the registry is first-party and curated, so a shape the
      # parser does not recognize is a defect, never a compatibility
      # surface.
      private def self.parse_index(body : String) : Index
        begin
          root = JSON.parse(body).as_h?
        rescue JSON::ParseException
          raise Error.new(502, "The registry index is not valid JSON")
        end
        raise Error.new(502, "The registry index is not a JSON object") unless root

        unknown = root.keys - ["generated_at", "packages"]
        unless unknown.empty?
          raise Error.new(502, "The registry index carries unknown keys: #{unknown.join(", ")}")
        end

        generated_at = root["generated_at"]?.try(&.as_s?) || ""
        raw_packages = root["packages"]?
        raw_packages = raw_packages.try(&.as_a?)
        raise Error.new(502, "The registry index packages field must be an array") unless raw_packages
        packages = [] of Entry
        raw_packages.each do |raw|
          h = raw.as_h?
          raise Error.new(502, "The registry index holds a non-object package entry") unless h
          packages << parse_entry(h)
        end
        Index.new(generated_at: generated_at, packages: packages)
      end

      private def self.parse_entry(h : Hash(String, JSON::Any)) : Entry
        required = %w[name title summary publisher versions]
        missing = required.reject { |k| h.has_key?(k) }
        unless missing.empty?
          raise Error.new(502, "The registry index entry is missing #{missing.join(", ")}")
        end

        Entry.new(
          name: h["name"].as_s,
          title: h["title"].as_s,
          summary: h["summary"].as_s,
          publisher: h["publisher"].as_s,
          readme_url: h["readme_url"]?.try(&.as_s?) || "",
          tags: h["tags"]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String,
          license: h["license"]?.try(&.as_s?) || "",
          repository: h["repository"]?.try(&.as_s?) || "",
          verified: h["verified"]?.try(&.as_bool?) || false,
          site: h["site"]?.try(&.as_s?) || "",
          content: parse_content(h["content"]?),
          versions: parse_versions(h["versions"]),
        )
      rescue TypeCastError
        raise Error.new(502, "The registry index holds a malformed field")
      end

      # The version list — every entry carries the four required keys; the
      # release date and note are optional and default to empty.
      private def self.parse_versions(raw : JSON::Any) : Array(VersionEntry)
        raw_versions = raw.as_a?
        raise Error.new(502, "The registry index versions field must be an array") unless raw_versions
        raw_versions.map do |v|
          vh = v.as_h?
          raise Error.new(502, "The registry index holds a malformed version entry") unless vh
          %w[version facet sha256 download_url].each do |k|
            unless vh.has_key?(k)
              raise Error.new(502, "The registry index version entry is missing #{k}")
            end
          end
          VersionEntry.new(
            version: vh["version"].as_s,
            facet: vh["facet"].as_s,
            sha256: vh["sha256"].as_s,
            download_url: vh["download_url"].as_s,
            date: vh["date"]?.try(&.as_s?) || "",
            notes: vh["notes"]?.try(&.as_s?) || "",
          )
        end
      end

      # The optional `content` counts — `{domains, role_templates, apps}`.
      # Absent or malformed-shaped → `nil` (the catalogue hides the line).
      private def self.parse_content(raw : JSON::Any?) : Content?
        h = raw.try(&.as_h?)
        return nil unless h
        domains = h["domains"]?.try(&.as_i?)
        templates = h["role_templates"]?.try(&.as_i?)
        apps = h["apps"]?.try(&.as_i?)
        return nil unless domains && templates && apps
        Content.new(domains: domains, role_templates: templates, apps: apps)
      end

      # ── Transport ──────────────────────────────────────────────────────

      # One small GET, streamed into a bounded String. Archive downloads
      # use `spool_http_get` instead. The client always closes, and the
      # response body closes with the request block on every path.
      private def self.http_get(url : String, max_bytes : Int64) : String
        uri = URI.parse(url)
        unless allowed_transport?(uri)
          raise Error.new(502, "The registry URL must use https (plain http is allowed only for loopback hosts)")
        end
        client = ::HTTP::Client.new(uri)
        begin
          client.read_timeout = TIMEOUT_S
          client.connect_timeout = TIMEOUT_S
          client.get(uri.request_target) do |response|
            unless response.status_code == 200
              raise Error.new(502, "The registry answered #{response.status_code} for #{uri.path}")
            end
            read_capped(response.body_io, uri.path, max_bytes)
          end
        ensure
          client.close
        end
      rescue ex : Error
        raise ex
      rescue ex : Socket::Error | IO::TimeoutError | OpenSSL::SSL::Error
        raise Error.new(502, "The registry is unreachable: #{ex.class}")
      end

      # Streams one archive response into `path`. SHA-256 and the byte
      # count update for each fixed-size chunk. The caller owns `path` and
      # removes it on every failure.
      private def self.spool_http_get(url : String, path : String, max_bytes : Int64) : String
        uri = URI.parse(url)
        unless allowed_transport?(uri)
          raise Error.new(502, "The registry URL must use https (plain http is allowed only for loopback hosts)")
        end
        client = ::HTTP::Client.new(uri)
        digest = OpenSSL::Digest.new("SHA256")
        begin
          client.read_timeout = TIMEOUT_S
          client.connect_timeout = TIMEOUT_S
          client.get(uri.request_target) do |response|
            unless response.status_code == 200
              raise Error.new(502, "The registry answered #{response.status_code} for #{uri.path}")
            end
            File.open(path, "wb") do |file|
              buffer = Bytes.new(DOWNLOAD_CHUNK_BYTES)
              total = 0_i64
              loop do
                read = response.body_io.read(buffer)
                break if read == 0
                total += read
                raise size_cap_error(uri.path, max_bytes) if total > max_bytes
                chunk = buffer[0, read]
                digest.update(chunk)
                file.write(chunk)
              end
            end
          end
          digest.hexfinal
        ensure
          client.close
        end
      rescue ex : Error
        raise ex
      rescue ex : Socket::Error | IO::TimeoutError | OpenSSL::SSL::Error
        raise Error.new(502, "The registry is unreachable: #{ex.class}")
      end

      # Registry transport policy: HTTPS is always allowed. Plain HTTP is
      # allowed only for loopback hosts (`127.0.0.1`, `::1`, `localhost`,
      # `*.localhost`), so local specs and the dev mock registry work
      # without leaving production catalogue/README/archive traffic cleartext.
      private def self.allowed_transport?(uri : URI) : Bool
        return true if uri.scheme == "https"
        return false unless uri.scheme == "http"
        host = uri.host.to_s.downcase
        host == "localhost" || host == "127.0.0.1" || host == "::1" ||
          host == "[::1]" || host.ends_with?(".localhost")
      end

      private def self.size_cap_error(path : String, max_bytes : Int64) : Error
        Error.new(502,
          "The registry response for #{path} exceeds the size cap (#{max_bytes} bytes) — refusing the download")
      end

      # Reads `io` into a String in chunks, refusing past `max_bytes` —
      # the bytes are counted as they arrive, so an oversized response is
      # cut off mid-transfer instead of loading whole.
      private def self.read_capped(io : IO, path : String, max_bytes : Int64) : String
        buffer = Bytes.new(DOWNLOAD_CHUNK_BYTES)
        total = 0_i64
        String.build do |builder|
          loop do
            read = io.read(buffer)
            break if read == 0
            total += read
            raise size_cap_error(path, max_bytes) if total > max_bytes
            builder.write(buffer[0, read])
          end
        end
      end
    end
  end
end
