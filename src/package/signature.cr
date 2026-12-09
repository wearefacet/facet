# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "log"
require "openssl"
require "base64"
require "../config"

module Facet
  module Package
    # Ed25519 detached signatures for the marketplace-package concern
    # (plan §4.5). The signature travels beside the archive — a
    # `<archive>.sig` file holding one line of standard base64 over the
    # 64-byte Ed25519 signature of the archive's exact bytes.
    #
    # The signing and verifying keys are Ed25519 PEM (SubjectPublicKeyInfo,
    # what `openssl genpkey -algorithm ed25519` produces). The math runs
    # through the system `openssl` binary — the same call-out pattern the
    # portable archive uses for tarballs: Facet assumes a Unix-like
    # environment, and no shard is added for one algorithm.
    #
    # Which keys an instance trusts:
    #
    # - `Signature::BUILTIN_KEY` — the first-party marketplace key shipped
    #   in the binary. Empty in the repository: the release build injects
    #   the production public key (the private half never lives here).
    # - `packages.trusted_keys` (config) — additional PEM keys for an
    #   organization's private registry.
    #
    # A signature verifies when it verifies under any trusted key. A
    # malformed PEM, a foreign key, and a tampered archive all answer
    # `false` — the caller refuses with one message and no detail, so a
    # failed check never becomes an oracle.
    module Signature
      Log = ::Log.for("facet.package.signature")

      # The first-party marketplace public key, injected at release build
      # time (see the module comment). Empty here — an empty list simply
      # trusts nothing built-in, and the config keys carry the trust.
      BUILTIN_KEY = ""

      # The `openssl` argument shapes. `-rawin` is required for Ed25519:
      # the algorithm signs raw input, there is no digest step.
      private def self.verify_openssl_args(key_path : String, data_path : String, sig_path : String)
        ["pkeyutl", "-verify", "-pubin", "-inkey", key_path, "-sigfile", sig_path, "-rawin", "-in", data_path]
      end

      # Verifies `sig_base64` over the file at `path` against the trusted
      # keys. Returns `false` when the signature is malformed, the key set
      # is empty, or openssl is missing — never raises for a bad input.
      def self.verify?(path : String, sig_base64 : String?) : Bool
        return false if sig_base64.nil? || sig_base64.strip.empty?

        keys = trusted_keys
        return false if keys.empty?

        sig_bytes = decode_signature(sig_base64)
        return false if sig_bytes.nil?

        sig_path = File.tempname("facet-pkg-sig")
        key_path = File.tempname("facet-pkg-key")
        begin
          File.write(sig_path, sig_bytes)
          keys.each do |pem|
            File.write(key_path, pem)
            return true if openssl_succeeds?(verify_openssl_args(key_path, path, sig_path))
          end
        ensure
          File.delete?(sig_path)
          File.delete?(key_path)
        end
        false
      end

      # Signs the file at `path` with the Ed25519 private key PEM at
      # `key_path` — the `facet package:sign` command's engine. Returns the
      # base64 signature, or raises `Error` with openssl's message.
      def self.sign(path : String, key_pem : String) : String
        key_path = File.tempname("facet-pkg-key")
        sig_path = File.tempname("facet-pkg-sig")
        begin
          File.write(key_path, key_pem)
          run!(["pkeyutl", "-sign", "-inkey", key_path, "-rawin", "-in", path, "-out", sig_path])
          Base64.strict_encode(File.read(sig_path))
        ensure
          File.delete?(key_path)
          File.delete?(sig_path)
        end
      end

      # The trusted key set: the built-in key (when the release build
      # injected one) plus the config's `packages.trusted_keys`. Malformed
      # entries are refused at load: a PEM that openssl cannot parse would
      # silently never match, so the loader raises instead (fail loud).
      def self.trusted_keys : Array(String)
        keys = [] of String
        keys << BUILTIN_KEY unless BUILTIN_KEY.empty?
        keys.concat(Config.instance.packages.trusted_keys)
        keys
      end

      private def self.decode_signature(sig_base64 : String) : Bytes?
        Base64.decode(sig_base64)
      rescue Base64::Error
        nil
      end

      private def self.openssl_succeeds?(args : Array(String)) : Bool
        Process.run("openssl", args, output: Process::Redirect::Close, error: Process::Redirect::Close).success?
      rescue File::NotFoundError
        Log.warn { "openssl binary not found — package signature verification cannot run" }
        false
      end

      private def self.run!(args : Array(String)) : Nil
        stderr = IO::Memory.new
        result = Process.run("openssl", args, output: Process::Redirect::Close, error: stderr)
        return if result.success?
        message = stderr.to_s.strip
        raise Error.new("openssl #{args.first} failed#{message.empty? ? "" : ": #{message}"}")
      rescue File::NotFoundError
        raise Error.new("openssl binary not found — package signing cannot run")
      end

      class Error < Exception
      end
    end
  end
end
