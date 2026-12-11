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
    record PackagesConfig,
      registry_url : String = "",
      trusted_keys : Array(String) = [] of String,
      max_bytes : Int64 = 262_144_000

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

      trusted_keys = packages_raw["trusted_keys"]?.try(&.as_a.map(&.as_s)) || [] of String

      PackagesConfig.new(
        registry_url: read_str(packages_raw["registry_url"]?) || "",
        trusted_keys: trusted_keys,
        max_bytes: max_bytes.to_i64,
      )
    end
  end
end
