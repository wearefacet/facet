# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"

require "../../src/package"

# Specs for `Package::Signature` — the detached Ed25519 signatures over a
# package archive's exact bytes (plan §4.5). The math runs through the
# system `openssl` binary; the trust set is `Signature::BUILTIN_KEY` plus
# the config's `packages.trusted_keys`.
#
# The private half of the fixed test keypair lives here; the public half
# is the `packages.trusted_keys` entry in `config.test.yml` (the same
# split the package HTTP specs rely on).
PKG_SIG_PRIVATE_KEY = <<-PEM
  -----BEGIN PRIVATE KEY-----
  MC4CAQAwBQYDK2VwBCIEIKmCTY1FfJYkKciK7zdIAwqeWY/dUUz+rlir2Di0b2Ik
  -----END PRIVATE KEY-----
  PEM

# A second keypair the trust set never carries — the foreign-key probe.
PKG_SIG_FOREIGN_KEY = <<-PEM
  -----BEGIN PRIVATE KEY-----
  MC4CAQAwBQYDK2VwBCIEIE517i/P9d0Yi2b89akTrP6W8VFNrt40g8Ztvt0lRMKC
  -----END PRIVATE KEY-----
  PEM

# Swaps the config singleton for one trusting the fixed test key, and
# restores the original after.
def with_pkg_trusted_key(&)
  original = Facet::Config.instance
  Facet::Config.instance = Facet::Config.new(
    artifact_grant_secret: "test-secret",
    packages: Facet::Config::PackagesConfig.new(trusted_keys: [PKG_SIG_PUBLIC_KEY]),
  )
  yield
ensure
  Facet::Config.instance = original if original
end

def with_pkg_no_trusted_keys(&)
  original = Facet::Config.instance
  Facet::Config.instance = Facet::Config.new(
    artifact_grant_secret: "test-secret",
    packages: Facet::Config::PackagesConfig.new,
  )
  yield
ensure
  Facet::Config.instance = original if original
end

# The public half of the fixed test keypair — also the
# `packages.trusted_keys` entry in `config.test.yml`.
def pkg_sig_public_key : String
  <<-PEM
  -----BEGIN PUBLIC KEY-----
  MCowBQYDK2VwAyEAdcom5GnE22qoJ09X6vXsKuFU/Ovht/gr7E7XCAMqQq4=
  -----END PUBLIC KEY-----
  PEM
end

PKG_SIG_PUBLIC_KEY = pkg_sig_public_key

describe Facet::Package::Signature do
  describe "sign + verify round-trip" do
    it "verifies a signature made over the same bytes" do
      with_pkg_trusted_key do
        path = File.tempname("facet-sig-spec")
        begin
          File.write(path, "package bytes")
          signature = Facet::Package::Signature.sign(path, PKG_SIG_PRIVATE_KEY)

          signature.size.should eq(88) # 64 raw bytes, strict base64
          Facet::Package::Signature.verify?(path, signature).should be_true
        ensure
          File.delete?(path)
        end
      end
    end

    it "verifies binary bytes of any shape" do
      with_pkg_trusted_key do
        path = File.tempname("facet-sig-spec")
        begin
          File.write(path, Bytes.new(1024, 0xA7_u8))
          signature = Facet::Package::Signature.sign(path, PKG_SIG_PRIVATE_KEY)
          Facet::Package::Signature.verify?(path, signature).should be_true
        ensure
          File.delete?(path)
        end
      end
    end

    it "refuses a signature over different bytes" do
      with_pkg_trusted_key do
        path = File.tempname("facet-sig-spec")
        other = File.tempname("facet-sig-spec-other")
        begin
          File.write(path, "original bytes")
          signature = Facet::Package::Signature.sign(path, PKG_SIG_PRIVATE_KEY)

          File.write(other, "tampered bytes")
          Facet::Package::Signature.verify?(other, signature).should be_false
        ensure
          File.delete?(path)
          File.delete?(other)
        end
      end
    end
  end

  describe "verify? refusals" do
    it "refuses a nil or empty signature" do
      with_pkg_trusted_key do
        path = File.tempname("facet-sig-spec")
        begin
          File.write(path, "bytes")
          Facet::Package::Signature.verify?(path, nil).should be_false
          Facet::Package::Signature.verify?(path, "").should be_false
          Facet::Package::Signature.verify?(path, "   ").should be_false
        ensure
          File.delete?(path)
        end
      end
    end

    it "refuses a malformed base64 signature" do
      with_pkg_trusted_key do
        path = File.tempname("facet-sig-spec")
        begin
          File.write(path, "bytes")
          Facet::Package::Signature.verify?(path, "not base64!!!").should be_false
        ensure
          File.delete?(path)
        end
      end
    end

    it "refuses when the trust set is empty" do
      with_pkg_no_trusted_keys do
        path = File.tempname("facet-sig-spec")
        begin
          File.write(path, "bytes")
          signature = Facet::Package::Signature.sign(path, PKG_SIG_PRIVATE_KEY)
          Facet::Package::Signature.verify?(path, signature).should be_false
        ensure
          File.delete?(path)
        end
      end
    end

    it "refuses a signature from a key the trust set does not carry" do
      with_pkg_trusted_key do
        path = File.tempname("facet-sig-spec")
        begin
          File.write(path, "bytes")
          foreign = Facet::Package::Signature.sign(path, PKG_SIG_FOREIGN_KEY)
          Facet::Package::Signature.verify?(path, foreign).should be_false
        ensure
          File.delete?(path)
        end
      end
    end
  end

  describe "sign failures" do
    it "raises on an invalid private key" do
      path = File.tempname("facet-sig-spec")
      begin
        File.write(path, "bytes")
        ex = expect_raises(Facet::Package::Signature::Error) do
          Facet::Package::Signature.sign(path, "not a pem key")
        end
        ex.message.should_not be_nil
        ex.message.not_nil!.should contain("openssl")
      ensure
        File.delete?(path)
      end
    end
  end
end
