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
    # - `Signature::BUILTIN_KEY` — a compile-time constant for a built-in
    #   first-party key. It is a literal empty string: no build step or
    #   macro sets it, so an instance trusts no built-in key.
    # - `packages.trusted_keys` (config) — the PEM keys an instance trusts:
    #   the registry it fetches from, and an organization's private-registry
    #   key.
    #
    # A signature verifies when it verifies under any trusted key. A
    # malformed PEM, a foreign key, and a tampered archive all answer
    # `false` — the caller refuses with one message and no detail, so a
    # failed check never becomes an oracle.
    module Signature
      Log = ::Log.for("facet.package.signature")

      # The built-in first-party marketplace public key. A literal empty
      # string — no build step injects a value, so an instance trusts no
      # built-in key until the operator configures `packages.trusted_keys`.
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

        # `File.tempfile` creates the file atomically with mode 0600, so
        # the key material is never readable by another local user.
        sig_file = File.tempfile("facet-pkg-sig", nil)
        sig_path = sig_file.path
        begin
          sig_file.write(sig_bytes)
          sig_file.close
          keys.each do |pem|
            key_file = File.tempfile("facet-pkg-key", nil)
            key_path = key_file.path
            begin
              key_file.print(pem)
              key_file.close
              return true if openssl_succeeds?(verify_openssl_args(key_path, path, sig_path))
            ensure
              File.delete?(key_path)
            end
          end
        ensure
          File.delete?(sig_path)
        end
        false
      end

      # Signs the file at `path` with the Ed25519 private key PEM at
      # `key_path` — the `facet package:sign` command's engine. Returns the
      # base64 signature, or raises `Error` with openssl's message.
      def self.sign(path : String, key_pem : String) : String
        key_file = File.tempfile("facet-pkg-key", nil)
        key_path = key_file.path
        sig_file = File.tempfile("facet-pkg-sig", nil)
        sig_path = sig_file.path
        begin
          key_file.print(key_pem)
          key_file.close
          sig_file.close
          run!(["pkeyutl", "-sign", "-inkey", key_path, "-rawin", "-in", path, "-out", sig_path])
          Base64.strict_encode(File.read(sig_path))
        ensure
          File.delete?(key_path)
          File.delete?(sig_path)
        end
      end

      # The trusted key set: the built-in key (empty, so it adds nothing)
      # plus the config's `packages.trusted_keys`, verbatim. The config
      # values pass through unvalidated: a malformed PEM never matches —
      # openssl refuses it — and the check answers `false` when no key
      # verifies.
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
