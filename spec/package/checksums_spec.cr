# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"

require "file_utils"

require "../../src/package/checksums"

module Facet
  module Package
    # A unique directory under `Dir.tempdir`, removed when the block
    # exits.
    def self.with_pkg_tempdir(& : String ->)
      path = File.join(Dir.tempdir, "facet-package-#{Random::Secure.hex(8)}")
      Dir.mkdir_p(path)
      begin
        yield path
      ensure
        FileUtils.rm_r(path) if Dir.exists?(path)
      end
    end
  end
end

module Facet
  module Package
    describe Checksums do
      it "lists every file, sorted, with two-space sha256sum format" do
        with_pkg_tempdir do |root|
          Dir.mkdir_p(File.join(root, "domains"))
          File.write(File.join(root, "package.yml"), "format: 1\n")
          File.write(File.join(root, "domains", "a.txt"), "a")
          File.write(File.join(root, "b.txt"), "b")

          lines = Checksums.compute(root)
          lines.map(&.path).should eq(["b.txt", "domains/a.txt", "package.yml"])
          lines.first.digest.size.should eq(64)

          content = Checksums.render(lines)
          content.should match(/\A[0-9a-f]{64}  b\.txt\n[0-9a-f]{64}  domains\/a\.txt\n[0-9a-f]{64}  package\.yml\n\z/)
        end
      end

      it "lists dotfiles like any other file" do
        with_pkg_tempdir do |root|
          Dir.mkdir_p(File.join(root, "dist", ".well-known"))
          File.write(File.join(root, "package.yml"), "format: 1\n")
          File.write(File.join(root, "dist", ".well-known", "assetlinks.json"), "{}\n")

          lines = Checksums.compute(root)
          lines.map(&.path).should eq(["dist/.well-known/assetlinks.json", "package.yml"])

          Checksums.write(root)
          Checksums.verify(root) # must not raise
        end
      end

      it "round-trips: verify accepts the tree it was written for" do
        with_pkg_tempdir do |root|
          File.write(File.join(root, "package.yml"), "format: 1\n")
          File.write(File.join(root, "README.md"), "hello\n")

          Checksums.write(root)
          Checksums.verify(root) # must not raise
        end
      end

      it "verify does not list CHECKSUMS itself" do
        with_pkg_tempdir do |root|
          File.write(File.join(root, "package.yml"), "format: 1\n")
          Checksums.write(root)
          Checksums.parse(File.read(File.join(root, Checksums::FILE_NAME))).map(&.path).should eq(["package.yml"])
        end
      end

      it "verify refuses a modified file" do
        with_pkg_tempdir do |root|
          File.write(File.join(root, "package.yml"), "format: 1\n")
          Checksums.write(root)
          File.write(File.join(root, "package.yml"), "format: 2\n")

          ex = expect_raises(Package::Error, /checksum mismatch: package\.yml/) do
            Checksums.verify(root)
          end
          ex.message.to_s.should contain("verification failed")
        end
      end

      it "verify refuses an unlisted file and names it" do
        with_pkg_tempdir do |root|
          File.write(File.join(root, "package.yml"), "format: 1\n")
          Checksums.write(root)
          File.write(File.join(root, "smuggled.yml"), "nope\n")

          expect_raises(Package::Error, /unlisted file present: smuggled\.yml/) do
            Checksums.verify(root)
          end
        end
      end

      it "verify refuses when a listed file went missing" do
        with_pkg_tempdir do |root|
          File.write(File.join(root, "package.yml"), "format: 1\n")
          File.write(File.join(root, "extra.yml"), "x\n")
          Checksums.write(root)
          File.delete(File.join(root, "extra.yml"))

          expect_raises(Package::Error, /listed file is missing: extra\.yml/) do
            Checksums.verify(root)
          end
        end
      end

      it "verify collects every problem, not just the first" do
        with_pkg_tempdir do |root|
          File.write(File.join(root, "a.yml"), "a\n")
          File.write(File.join(root, "b.yml"), "b\n")
          Checksums.write(root)
          File.write(File.join(root, "a.yml"), "changed\n")
          File.write(File.join(root, "c.yml"), "new\n")

          ex = expect_raises(Package::Error) do
            Checksums.verify(root)
          end
          message = ex.message.to_s
          message.should contain("checksum mismatch: a.yml")
          message.should contain("unlisted file present: c.yml")
        end
      end

      it "read refuses a missing CHECKSUMS file" do
        with_pkg_tempdir do |root|
          File.write(File.join(root, "package.yml"), "format: 1\n")

          expect_raises(Package::Error, /CHECKSUMS is missing/) do
            Checksums.read(root)
          end
        end
      end

      it "parse names a malformed line" do
        expect_raises(Package::Error, /line 2/) do
          Checksums.parse("#{"a" * 64}  a.txt\nnot-a-digest b.txt\n")
        end
      end

      it "parse accepts single-space separators only in strict two-space form" do
        # One space is the binary-mode `sha256sum` marker; this format is
        # text-mode and strict.
        expect_raises(Package::Error, /line 1/) do
          Checksums.parse("#{"a" * 64} a.txt\n")
        end
      end
    end
  end
end
