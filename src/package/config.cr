# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "yaml"

module Facet
  # ── `packages:` section of `Facet::Config` ─────────────────────────────
  #
  # The `packages:` record and its YAML loader live here, next to the
  # marketplace-package concern. `Facet::Config` (src/config.cr) declares
  # the `packages` field and calls `load_packages` when it parses the file.
  class Config
    # ── Marketplace packages ─────────────────────────────────────────────
    #
    # Trust and transport knobs for the marketplace-package concern
    # (`doc/backend/packages.md`). Returns the defaults when the `packages:`
    # section is absent — the section is optional; an instance without it
    # has no registry (remote fetch disabled) and trusts no extra keys.
    #
    # - `registry_url` — the base URL of the static registry (the URL the
    #   catalog fetches `index.json` from). Empty (the default) disables
    #   remote fetch: the catalog route answers `enabled: false` and the
    #   `{name, version}` install source refuses with `422`. A private
    #   registry points the URL at its own CDN.
    # - `trusted_keys` — additional Ed25519 public keys (PEM,
    #   SubjectPublicKeyInfo) the signature check accepts beside the key
    #   built into the binary. An organization's private registry signs
    #   with its own key; the operator lists it here.
    # - `max_bytes` — the upload cap of one package archive (the plan's
    #   own cap, not `artifact.max_upload_bytes`). The install, plan, and
    #   upgrade routes answer `413` past it.
    # - `max_entries` — the maximum number of entries in one package zip.
    # - `metadata_max_bytes` — the maximum size of one package metadata file.
    # - `registry_index_max_bytes` — the maximum size of the registry index.
    # - `registry_signature_max_bytes` — the maximum size of one detached signature.
    # - `registry_readme_max_bytes` — the maximum size of one registry README.
    record PackagesConfig,
      registry_url : String = "",
      trusted_keys : Array(String) = [] of String,
      max_bytes : Int64 = 262_144_000,
      max_entries : Int32 = 10_000,
      metadata_max_bytes : Int64 = 1_048_576,
      registry_index_max_bytes : Int64 = 4_194_304,
      registry_signature_max_bytes : Int64 = 65_536,
      registry_readme_max_bytes : Int64 = 1_048_576

    # Parses the marketplace-package config from the YAML document. The
    # section is optional; every key keeps its default when absent.
    private def self.load_packages(raw : YAML::Any) : PackagesConfig
      packages_raw = raw["packages"]?
      return PackagesConfig.new if packages_raw.nil? || packages_raw.raw.nil?

      max_bytes = read_int(packages_raw["max_bytes"]?, 262_144_000)
      if max_bytes < 1
        raise ArgumentError.new(
          "packages.max_bytes must be a positive number of bytes (got #{max_bytes})"
        )
      end

      max_entries = read_int(packages_raw["max_entries"]?, 10_000)
      metadata_max_bytes = read_int(packages_raw["metadata_max_bytes"]?, 1_048_576)
      registry_index_max_bytes = read_int(packages_raw["registry_index_max_bytes"]?, 4_194_304)
      registry_signature_max_bytes = read_int(packages_raw["registry_signature_max_bytes"]?, 65_536)
      registry_readme_max_bytes = read_int(packages_raw["registry_readme_max_bytes"]?, 1_048_576)
      {
        "max_entries"                  => max_entries,
        "metadata_max_bytes"           => metadata_max_bytes,
        "registry_index_max_bytes"     => registry_index_max_bytes,
        "registry_signature_max_bytes" => registry_signature_max_bytes,
        "registry_readme_max_bytes"    => registry_readme_max_bytes,
      }.each do |key, value|
        if value < 1
          raise ArgumentError.new("packages.#{key} must be a positive number (got #{value})")
        end
      end

      trusted_keys = packages_raw["trusted_keys"]?.try(&.as_a.map(&.as_s)) || [] of String

      PackagesConfig.new(
        registry_url: read_str(packages_raw["registry_url"]?) || "",
        trusted_keys: trusted_keys,
        max_bytes: max_bytes.to_i64,
        max_entries: max_entries,
        metadata_max_bytes: metadata_max_bytes.to_i64,
        registry_index_max_bytes: registry_index_max_bytes.to_i64,
        registry_signature_max_bytes: registry_signature_max_bytes.to_i64,
        registry_readme_max_bytes: registry_readme_max_bytes.to_i64,
      )
    end
  end
end
