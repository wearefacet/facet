# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"

require "json"
require "yaml"
require "file_utils"
require "digest/crc32"

require "../../src/domain/portable/archive"
require "../../src/package/archive"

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

    # Swaps the config singleton for one with a small `packages.max_bytes`
    # and restores the original after — the unpack cap in `Archive.read_zip`
    # derives from it.
    def self.with_package_cap(
      max_bytes : Int64,
      max_entries : Int32 = 10_000,
      metadata_max_bytes : Int64 = 1_048_576,
      &
    ) : Nil
      original = Facet::Config.instance
      Facet::Config.instance = Facet::Config.new(
        artifact_grant_secret: "test-secret",
        packages: Facet::Config::PackagesConfig.new(
          max_bytes: max_bytes,
          max_entries: max_entries,
          metadata_max_bytes: metadata_max_bytes,
        ),
      )
      yield
    ensure
      Facet::Config.instance = original if original
    end

    # Writes a minimal but complete `format_version: 2` domain bundle
    # for `domain` — the shape `facet domain:export` produces.
    def self.write_domain_bundle(root : String, domain : String) : Nil
      bundle_dir = File.join(root, "domains", "#{domain}.facet-domain")
      Dir.mkdir_p(File.join(bundle_dir, "doctypes"))
      Dir.mkdir_p(File.join(bundle_dir, "views", "#{domain}.Widget", "document_views"))

      File.write(File.join(bundle_dir, "bundle.yml"),
        "format_version: 2\nsource_domain: #{domain}\nexported_at: \"2026-01-01T00:00:00Z\"\nfacet_version: 0.2.7\n")
      File.write(File.join(bundle_dir, "domain.yml"),
        "content:\n  description: test domain\n  color: \"#abc\"\nmeta: {}\n")
      File.write(File.join(bundle_dir, "doctypes", "#{domain}.Widget.yml"),
        "content:\n  doctype: Widget\n  domain: #{domain}\n  fields: {}\nmeta:\n  parent_id: #{domain}\n")
      File.write(File.join(bundle_dir, "views", "#{domain}.Widget", "document_views", "view.yml"),
        "content:\n  parent_doctype: #{domain}.Widget\n  kind: view\n  template: {}\nmeta:\n  parent_id: #{domain}.Widget\n")
    end

    # Writes a complete package source directory for `crm-b2b` 1.2.0.
    def self.write_package_source(root : String) : Nil
      File.write(File.join(root, "package.yml"), <<-YAML
        format: 1
        name: crm-b2b
        version: 1.2.0
        title: CRM for B2B
        summary: Companies, contacts, deals, pipeline.
        publisher: amplitude
        license: Apache-2.0
        facet: ">=0.2.0"
        provides:
          domains: [crm]
          role_templates: [crm_sales]
          apps: [pipeline-board]
        requires:
          domains: [iam]
        YAML
      )

      write_domain_bundle(root, "crm")

      Dir.mkdir_p(File.join(root, "role_templates"))
      File.write(File.join(root, "role_templates", "crm_sales.yml"),
        "content:\n  label: CRM Sales\n  level: 3\n  permissions: []\nmeta: {}\n")

      Dir.mkdir_p(File.join(root, "roles"))
      File.write(File.join(root, "roles", "sales.yml"),
        "name: sales\nlabel: Sales\nlevel: 3\ntemplate_refs: [crm_sales]\n")

      app_dir = File.join(root, "apps", "pipeline-board")
      Dir.mkdir_p(File.join(app_dir, "dist"))
      File.write(File.join(app_dir, "app.yml"), "title: Pipeline Board\ngrants: []\n")
      File.write(File.join(app_dir, "dist", "index.html"), "<html></html>\n")

      Dir.mkdir_p(File.join(root, "seed", "crm.Widget"))
      File.write(File.join(root, "seed", "crm.Widget", "stage1.yml"),
        "content:\n  label: New\nmeta: {}\n")
    end

    # Builds the `.facet-pkg` for `root`'s package source and returns
    # its path.
    def self.build_package(root : String, name : String = "crm-b2b-1.2.0.facet-pkg") : String
      scratch = File.join(root, "stage-#{Random::Secure.hex(4)}")
      Dir.mkdir_p(scratch)
      Archive.stage(root, scratch)
      Checksums.write(scratch)
      pkg = Archive.write_zip(scratch, File.join(root, name))
      FileUtils.rm_r(scratch)
      pkg
    end

    # Reads a zip and closes its extraction directory after the block.
    def self.with_pkg_archive(path : String, & : Archive::Envelope ->) : Nil
      envelope = Archive.read(path)
      begin
        yield envelope
      ensure
        envelope.close
      end
      nil
    end
  end
end

private def read_package_uint16(bytes : Bytes, offset : Int32) : UInt16
  bytes[offset].to_u16 | (bytes[offset + 1].to_u16 << 8)
end

private def read_package_uint32(bytes : Bytes, offset : Int32) : UInt32
  value = 0_u32
  4.times do |index|
    value |= bytes[offset + index].to_u32 << (index * 8)
  end
  value
end

private def write_package_uint16(bytes : Bytes, offset : Int32, value : UInt16) : Nil
  2.times do |index|
    bytes[offset + index] = ((value >> (index * 8)) & 0xff).to_u8
  end
end

private def write_package_uint32(bytes : Bytes, offset : Int32, value : UInt32) : Nil
  4.times do |index|
    bytes[offset + index] = ((value >> (index * 8)) & 0xff).to_u8
  end
end

private def write_package_legacy_entry_count(path : String, count : UInt16) : Nil
  bytes = File.read(path).to_slice.dup
  eocd_offset = bytes.size - 22
  write_package_uint16(bytes, eocd_offset + 8, count)
  write_package_uint16(bytes, eocd_offset + 10, count)
  File.open(path, "wb", &.write(bytes))
end

private def write_package_end_comment_length(path : String, length : UInt16) : Nil
  bytes = File.read(path).to_slice.dup
  write_package_uint16(bytes, bytes.size - 2, length)
  File.open(path, "wb", &.write(bytes))
end

private def write_package_central_local_offset(path : String, offset : UInt32) : Nil
  bytes = File.read(path).to_slice.dup
  eocd_offset = bytes.size - 22
  central_offset = read_package_uint32(bytes, eocd_offset + 16).to_i
  write_package_uint32(bytes, central_offset + 42, offset)
  File.open(path, "wb", &.write(bytes))
end

private def package_deflated_bytes(path : String) : Bytes
  Compress::Zip::Writer.open(path) do |zip|
    zip.add("entry.yml", IO::Memory.new("payload payload payload"))
  end
  File.read(path).to_slice.dup
end

private def write_package_with_compression_method(path : String, method : UInt16) : Nil
  bytes = package_deflated_bytes(path)
  eocd_offset = bytes.size - 22
  central_offset = read_package_uint32(bytes, eocd_offset + 16).to_i
  write_package_uint16(bytes, 8, method)
  write_package_uint16(bytes, central_offset + 10, method)
  File.open(path, "wb", &.write(bytes))
end

private def write_package_damaged_deflate(path : String) : Nil
  bytes = package_deflated_bytes(path)
  name_size = read_package_uint16(bytes, 26).to_i
  extra_size = read_package_uint16(bytes, 28).to_i
  # BFINAL=1 and BTYPE=3 select the reserved deflate block type.
  bytes[30 + name_size + extra_size] = 0x07_u8
  File.open(path, "wb", &.write(bytes))
end

private def write_package_deflated_directory(path : String) : Nil
  Compress::Zip::Writer.open(path) do |zip|
    zip.add("assets/", IO::Memory.new("directory payload"))
    zip.add("entry.yml", IO::Memory.new("x"))
  end
  bytes = File.read(path).to_slice.dup
  name_size = read_package_uint16(bytes, 26).to_i
  extra_size = read_package_uint16(bytes, 28).to_i
  bytes[30 + name_size + extra_size] = 0x07_u8
  File.open(path, "wb", &.write(bytes))
end

private def write_package_stored_descriptor_zip(root : String, path : String) : Nil
  entries = [] of Tuple(UInt32, UInt32, UInt32, String)
  dos_date = (((2026 - 1980) << 9) | (1 << 5) | 1).to_u16

  File.open(path, "wb") do |file|
    format = IO::ByteFormat::LittleEndian
    files = Dir.glob(File.join(root, "**", "*")).select { |candidate| File.file?(candidate) }.sort!
    files.each do |source|
      name = source[(root.size + 1)..]
      body = File.read(source).to_slice
      crc = Digest::CRC32.checksum(body)
      size = body.size.to_u32
      offset = file.pos.to_u32

      file.write_bytes(0x04034b50_u32, format)
      file.write_bytes(20_u16, format)
      file.write_bytes(0x0808_u16, format)
      file.write_bytes(0_u16, format)
      file.write_bytes(0_u16, format)
      file.write_bytes(dos_date, format)
      file.write_bytes(0_u32, format)
      file.write_bytes(0_u32, format)
      file.write_bytes(0_u32, format)
      file.write_bytes(name.bytesize.to_u16, format)
      file.write_bytes(0_u16, format)
      file << name
      file.write(body)
      file.write_bytes(0x08074b50_u32, format)
      file.write_bytes(crc, format)
      file.write_bytes(size, format)
      file.write_bytes(size, format)
      entries << {offset, crc, size, name}
    end

    central_offset = file.pos.to_u32
    entries.each do |offset, crc, size, name|
      file.write_bytes(0x02014b50_u32, format)
      file.write_bytes(20_u16, format)
      file.write_bytes(20_u16, format)
      file.write_bytes(0x0808_u16, format)
      file.write_bytes(0_u16, format)
      file.write_bytes(0_u16, format)
      file.write_bytes(dos_date, format)
      file.write_bytes(crc, format)
      file.write_bytes(size, format)
      file.write_bytes(size, format)
      file.write_bytes(name.bytesize.to_u16, format)
      file.write_bytes(0_u16, format)
      file.write_bytes(0_u16, format)
      file.write_bytes(0_u16, format)
      file.write_bytes(0_u16, format)
      file.write_bytes(0_u32, format)
      file.write_bytes(offset, format)
      file << name
    end
    central_size = file.pos.to_u32 - central_offset

    file.write_bytes(0x06054b50_u32, format)
    file.write_bytes(0_u16, format)
    file.write_bytes(0_u16, format)
    file.write_bytes(entries.size.to_u16, format)
    file.write_bytes(entries.size.to_u16, format)
    file.write_bytes(central_size, format)
    file.write_bytes(central_offset, format)
    file.write_bytes(0_u16, format)
  end
end

module Facet
  module Package
    describe Archive do
      describe ".read_directory" do
        it "reads every section of a package source tree" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)

            envelope = Archive.read_directory(root, verify_checksums: false)
            envelope.manifest.name.should eq("crm-b2b")
            envelope.domains.size.should eq(1)
            envelope.domains.first.name.should eq("crm")
            envelope.domains.first.bundle.source_domain.should eq("crm")
            envelope.domains.first.bundle.doctypes.map(&.[:doctype]).should eq(["crm.Widget"])
            envelope.role_templates.map(&.name).should eq(["crm_sales"])
            envelope.roles.map(&.name).should eq(["sales"])
            envelope.apps.map(&.slug).should eq(["pipeline-board"])
            envelope.apps.first.dist.keys.should eq(["index.html"])
            envelope.seed.keys.should eq(["crm.Widget"])
            envelope.seed["crm.Widget"].first.id.should eq("stage1")
            envelope.readme.should be_nil
          end
        end

        it "reads README.md when present" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            File.write(File.join(root, "README.md"), "# CRM for B2B\n")

            envelope = Archive.read_directory(root, verify_checksums: false)
            envelope.readme.should eq("# CRM for B2B\n")
          end
        end

        it "refuses a stray file under domains/" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            File.write(File.join(root, "domains", "notes.txt"), "x")

            expect_raises(Package::Error, /domains\/notes\.txt: unexpected entry/) do
              Archive.read_directory(root, verify_checksums: false)
            end
          end
        end

        it "refuses a broken domain bundle and names the file" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            File.write(File.join(root, "domains", "crm.facet-domain", "bundle.yml"), "format_version: 9\n")

            expect_raises(Package::Error, /format_version/) do
              Archive.read_directory(root, verify_checksums: false)
            end
          end
        end

        it "refuses an app directory without app.yml" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            Dir.mkdir_p(File.join(root, "apps", "broken"))

            expect_raises(Package::Error, /apps\/broken: app\.yml is missing/) do
              Archive.read_directory(root, verify_checksums: false)
            end
          end
        end

        it "names the file when a section entry has a YAML error" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            File.write(File.join(root, "roles", "sales.yml"), "label: [unclosed\n")

            expect_raises(Package::Error, /roles\/sales\.yml: line \d+/) do
              Archive.read_directory(root, verify_checksums: false)
            end
          end
        end

        it "honours verify_checksums: true on a built tree" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            Checksums.write(root)

            Archive.read_directory(root, verify_checksums: true) # must not raise
          end
        end

        it "reads dist dotfiles that CHECKSUMS covers" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            dot = File.join(root, "apps", "pipeline-board", "dist", ".well-known")
            Dir.mkdir_p(dot)
            File.write(File.join(dot, "apple-app-site-association"), "{}\n")
            Checksums.write(root)

            envelope = Archive.read_directory(root, verify_checksums: true)
            envelope.apps.first.dist.keys.should eq([".well-known/apple-app-site-association", "index.html"])
          end
        end

        it "refuses a built tree whose checksums no longer match" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            Checksums.write(root)
            File.write(File.join(root, "roles", "sales.yml"), "label: edited\nlevel: 3\ntemplate_refs: [crm_sales]\n")

            expect_raises(Package::Error, /checksum mismatch: roles\/sales\.yml/) do
              Archive.read_directory(root, verify_checksums: true)
            end
          end
        end
      end

      describe ".read" do
        it "round-trips a built .facet-pkg zip" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            pkg = Package.build_package(root)

            Package.with_pkg_archive(pkg) do |envelope|
              envelope.manifest.name.should eq("crm-b2b")
              envelope.domains.first.bundle.doctypes.size.should eq(1)
              envelope.role_templates.map(&.name).should eq(["crm_sales"])
              envelope.apps.first.dist.keys.should eq(["index.html"])
              envelope.seed["crm.Widget"].size.should eq(1)
            end
          end
        end

        it "carries dist dotfiles through the built zip round trip" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            dot = File.join(root, "apps", "pipeline-board", "dist", ".well-known")
            Dir.mkdir_p(dot)
            File.write(File.join(dot, "apple-app-site-association"), "{}\n")
            pkg = Package.build_package(root)

            # The read verifies CHECKSUMS first: the dotfile must be both
            # inside the zip and listed on the sheet for this to pass.
            Package.with_pkg_archive(pkg) do |envelope|
              content = envelope.apps.first.dist[".well-known/apple-app-site-association"]
              content.read.should eq("{}\n".to_slice)
            end
          end
        end

        it "refuses a zip whose unpacked size exceeds the cap" do
          Package.with_pkg_tempdir do |root|
            Package.with_package_cap(1024) do
              pkg = File.join(root, "bomb.facet-pkg")
              Compress::Zip::Writer.open(pkg) do |zip|
                # 20 KiB of a single byte compresses to almost nothing —
                # the zip is small, its unpacked total is not.
                zip.add("big.yml", IO::Memory.new("a" * 20_480))
              end

              expect_raises(Package::Error, /unpacked size exceeds the cap/) do
                Archive.read(pkg)
              end
            end
          end
        end

        it "refuses a zip whose files each fit the cap but whose total passes it" do
          Package.with_pkg_tempdir do |root|
            Package.with_package_cap(1024) do
              pkg = File.join(root, "sliced.facet-pkg")
              Compress::Zip::Writer.open(pkg) do |zip|
                # Three files of 4 KiB: each one stays well under the
                # cap (10 × 1024), only their sum passes it.
                3.times do |i|
                  zip.add("part-#{i}.yml", IO::Memory.new("a" * 4096))
                end
              end

              expect_raises(Package::Error, /total unpacked size exceeds the cap/) do
                Archive.read(pkg)
              end
            end
          end
        end

        it "extracts a zip whose total unpacked size sits just under the cap" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            pkg = Package.build_package(root)

            # The package zip we built tells the truth about its sizes:
            # the sum is the exact total read_zip will write.
            total = Compress::Zip::File.open(pkg) do |zip|
              zip.entries.sum(&.uncompressed_size.to_i64)
            end
            # The cap is max_bytes × 10; this factor leaves the total
            # under the cap by less than ten bytes — the pass side of
            # the boundary.
            Package.with_package_cap(total // 10 + 1) do
              Package.with_pkg_archive(pkg) do |envelope|
                envelope.manifest.name.should eq("crm-b2b")
              end
            end
          end
        end

        it "refuses a zip over the entry cap before extraction" do
          Package.with_pkg_tempdir do |root|
            Package.with_package_cap(1024, max_entries: 2) do
              pkg = File.join(root, "many.facet-pkg")
              Compress::Zip::Writer.open(pkg) do |zip|
                3.times do |i|
                  zip.add("entry-#{i}.yml", IO::Memory.new("x"))
                end
              end
              before = Dir.glob(File.join(Dir.tempdir, "facet-package-extract*")).sort

              expect_raises(Package::Error, /entry count exceeds/) do
                Archive.read(pkg)
              end
              Dir.glob(File.join(Dir.tempdir, "facet-package-extract*")).sort.should eq(before)
            end
          end
        end

        it "refuses an over-limit end-record count before central-directory allocation" do
          Package.with_pkg_tempdir do |root|
            Package.with_package_cap(1024, max_entries: 2) do
              pkg = File.join(root, "over-limit-end-record.facet-pkg")
              Compress::Zip::Writer.open(pkg) do |zip|
                zip.add("entry.yml", IO::Memory.new("x"))
              end
              write_package_legacy_entry_count(pkg, 3_u16)
              before = Dir.glob(File.join(Dir.tempdir, "facet-package-extract*")).sort

              expect_raises(Package::Error, /entry count exceeds/) do
                Archive.read(pkg)
              end
              Dir.glob(File.join(Dir.tempdir, "facet-package-extract*")).sort.should eq(before)
            end
          end
        end

        it "enforces the entry cap with a valid over-cap entry" do
          Package.with_pkg_tempdir do |root|
            Package.with_package_cap(1024, max_entries: 2) do
              pkg = File.join(root, "incremental-cap.facet-pkg")
              Compress::Zip::Writer.open(pkg) do |zip|
                3.times do |i|
                  zip.add("entry-#{i}.yml", IO::Memory.new("x"))
                end
              end
              before = Dir.glob(File.join(Dir.tempdir, "facet-package-extract*")).sort

              expect_raises(Package::Error, /entry count exceeds/) do
                Archive.read(pkg)
              end
              Dir.glob(File.join(Dir.tempdir, "facet-package-extract*")).sort.should eq(before)
            end
          end
        end

        it "accepts a zip exactly at its entry cap" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            pkg = Package.build_package(root)
            count = Compress::Zip::File.open(pkg, &.entries.size)

            Package.with_package_cap(1_048_576, max_entries: count) do
              Package.with_pkg_archive(pkg) do |envelope|
                envelope.manifest.name.should eq("crm-b2b")
              end
            end
          end
        end

        it "refuses a corrupted end record during preflight and removes extraction scratch" do
          Package.with_pkg_tempdir do |root|
            Package.with_package_cap(1_048_576) do
              Package.write_package_source(root)
              pkg = Package.build_package(root)
              write_package_end_comment_length(pkg, 1_u16)
              before = Dir.glob(File.join(Dir.tempdir, "facet-package-extract*")).sort

              expect_raises(Package::Error, /invalid zip end record/) do
                Archive.read(pkg)
              end
              Dir.glob(File.join(Dir.tempdir, "facet-package-extract*")).sort.should eq(before)
            end
          end
        end

        it "maps a central local offset OverflowError and removes extraction scratch" do
          Package.with_pkg_tempdir do |root|
            Package.with_package_cap(1_048_576) do
              Package.write_package_source(root)
              pkg = Package.build_package(root)
              write_package_central_local_offset(pkg, 0xffffffff_u32)
              before = Dir.glob(File.join(Dir.tempdir, "facet-package-extract*")).sort

              expect_raises(Package::Error, /Unreadable zip archive/) do
                Archive.read(pkg)
              end
              Dir.glob(File.join(Dir.tempdir, "facet-package-extract*")).sort.should eq(before)
            end
          end
        end

        it "extracts non-empty STORED entries with bit 3 and data descriptors" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            stage = File.join(root, "stored-stage")
            Archive.stage(root, stage)
            Checksums.write(stage)
            pkg = File.join(root, "stored-descriptors.facet-pkg")
            write_package_stored_descriptor_zip(stage, pkg)

            bytes = File.read(pkg).to_slice
            read_package_uint16(bytes, 6).should eq(0x0808_u16)
            read_package_uint16(bytes, 8).should eq(0_u16)
            read_package_uint32(bytes, 18).should eq(0_u32)

            Package.with_pkg_archive(pkg) do |envelope|
              envelope.manifest.name.should eq("crm-b2b")
              envelope.seed["crm.Widget"].first.id.should eq("stage1")
            end
          end
        end

        it "rejects an over-cap entry without decompressing a directory payload" do
          Package.with_pkg_tempdir do |root|
            Package.with_package_cap(1024, max_entries: 1) do
              pkg = File.join(root, "directory-payload.facet-pkg")
              write_package_deflated_directory(pkg)
              before = Dir.glob(File.join(Dir.tempdir, "facet-package-extract*")).sort

              expect_raises(Package::Error, /entry count exceeds/) do
                Archive.read(pkg)
              end
              Dir.glob(File.join(Dir.tempdir, "facet-package-extract*")).sort.should eq(before)
            end
          end
        end

        it "translates an invalid compression method and removes extraction scratch" do
          Package.with_pkg_tempdir do |root|
            Package.with_package_cap(1024) do
              pkg = File.join(root, "invalid-method.facet-pkg")
              write_package_with_compression_method(pkg, 99_u16)
              before = Dir.glob(File.join(Dir.tempdir, "facet-package-extract*")).sort

              expect_raises(Package::Error, /Unreadable zip archive/) do
                Archive.read(pkg)
              end
              Dir.glob(File.join(Dir.tempdir, "facet-package-extract*")).sort.should eq(before)
            end
          end
        end

        it "translates damaged deflated bytes and removes extraction scratch" do
          Package.with_pkg_tempdir do |root|
            Package.with_package_cap(1024) do
              pkg = File.join(root, "damaged-deflate.facet-pkg")
              write_package_damaged_deflate(pkg)
              before = Dir.glob(File.join(Dir.tempdir, "facet-package-extract*")).sort

              expect_raises(Package::Error, /Unreadable zip archive/) do
                Archive.read(pkg)
              end
              Dir.glob(File.join(Dir.tempdir, "facet-package-extract*")).sort.should eq(before)
            end
          end
        end

        it "refuses metadata over the per-file cap" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            manifest_path = File.join(root, "package.yml")
            cap = File.size(manifest_path)
            File.write(File.join(root, "README.md"), "x" * (cap + 1))

            Package.with_package_cap(4096, metadata_max_bytes: cap) do
              expect_raises(Package::Error, /README\.md: metadata exceeds the cap/) do
                Archive.read_directory(root, verify_checksums: false)
              end
            end
          end
        end

        it "caps read_file sidecars" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            seed = File.join(root, "seed", "crm.Widget")
            File.write(File.join(seed, "label.txt"), "x" * 5000)
            File.write(File.join(seed, "stage1.yml"),
              "content:\n  label: !read_file label.txt\nmeta: {}\n")

            Package.with_package_cap(8192, metadata_max_bytes: 4096_i64) do
              expect_raises(Package::Error, /label\.txt: metadata exceeds the cap/) do
                Archive.read_directory(root, verify_checksums: false)
              end
            end
          end
        end

        it "keeps valid read_file sidecars through a zip round trip" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            seed = File.join(root, "seed", "crm.Widget")
            File.write(File.join(seed, "label.txt"), "New\n")
            File.write(File.join(seed, "stage1.yml"),
              "content:\n  label: !read_file label.txt\nmeta: {}\n")
            pkg = Package.build_package(root)

            Package.with_pkg_archive(pkg) do |envelope|
              row = envelope.seed["crm.Widget"].first
              row.entry.content["label"].as_s.should eq("New\n")
            end
          end
        end

        it "iterates dist paths and seed rows and cleans the extraction" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            dist = File.join(root, "apps", "pipeline-board", "dist")
            seed = File.join(root, "seed", "crm.Widget")
            10.times do |i|
              File.write(File.join(dist, "asset-#{i}.txt"), "asset #{i}\n")
              File.write(File.join(seed, "stage-#{i}.yml"), "content:\n  label: Stage #{i}\nmeta: {}\n")
            end
            pkg = Package.build_package(root)
            envelope = Archive.read(pkg)
            dist_path = envelope.apps.first.dist["index.html"].path.as(String)
            begin
              envelope.apps.first.dist.size.should eq(11)
              envelope.apps.first.dist.each_value do |content|
                File.file?(content.path.as(String)).should be_true
              end
              ids = [] of String
              envelope.seed.each_row do |qualified, doc|
                ids << doc.id if qualified == "crm.Widget"
              end
              ids.size.should eq(11)
              envelope.seed.size.should eq(11)
            ensure
              envelope.close
            end
            File.exists?(dist_path).should be_false
          end
        end

        it "refuses a zip with a path-traversal entry name" do
          Package.with_pkg_tempdir do |root|
            pkg = File.join(root, "evil.facet-pkg")
            Compress::Zip::Writer.open(pkg) do |zip|
              zip.add("../escape.yml", IO::Memory.new("x"))
            end

            expect_raises(Package::Error, /Unsafe zip entry name/) do
              Archive.read(pkg)
            end
          end
        end

        it "refuses a zip without package.yml" do
          Package.with_pkg_tempdir do |root|
            pkg = File.join(root, "empty.facet-pkg")
            Compress::Zip::Writer.open(pkg) do |zip|
              zip.add("nothing.txt", IO::Memory.new("x"))
            end

            expect_raises(Package::Error, /No package\.yml found/) do
              Archive.read(pkg)
            end
          end
        end

        it "refuses a missing path" do
          expect_raises(Package::Error, /does not exist/) do
            Archive.read("/nonexistent/pkg.facet-pkg")
          end
        end
      end

      describe ".stage" do
        it "copies the layout and reports stray source entries" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            File.write(File.join(root, "notes.txt"), "not part of the package")

            target = File.join(root, "staged")
            ignored = Archive.stage(root, target)

            File.file?(File.join(target, "package.yml")).should be_true
            File.file?(File.join(target, "domains", "crm.facet-domain", "bundle.yml")).should be_true
            File.file?(File.join(target, "apps", "pipeline-board", "dist", "index.html")).should be_true
            File.file?(File.join(target, "seed", "crm.Widget", "stage1.yml")).should be_true
            File.file?(File.join(target, "notes.txt")).should be_false
            ignored.should contain("notes.txt")
          end
        end
      end

      describe ".validate" do
        it "accepts a consistent package" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            envelope = Archive.read_directory(root, verify_checksums: false)

            Archive.validate(envelope).should be_empty
          end
        end

        it "reports a provides domain with no bundle directory" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            FileUtils.rm_r(File.join(root, "domains", "crm.facet-domain"))
            envelope = Archive.read_directory(root, verify_checksums: false)

            problems = Archive.validate(envelope)
            problems.join("\n").should contain("domains/crm.facet-domain is missing")
          end
        end

        it "reports an unbundled domain directory" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            Package.write_domain_bundle(root, "extra")
            envelope = Archive.read_directory(root, verify_checksums: false)

            problems = Archive.validate(envelope)
            problems.join("\n").should contain("domains/extra.facet-domain is present but not listed")
          end
        end

        it "reports a bundle whose source_domain disagrees with its slot" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            bundle_dir = File.join(root, "domains", "crm.facet-domain")
            content = File.read(File.join(bundle_dir, "bundle.yml"))
            File.write(File.join(bundle_dir, "bundle.yml"), content.gsub("source_domain: crm", "source_domain: other"))
            envelope = Archive.read_directory(root, verify_checksums: false)

            problems = Archive.validate(envelope)
            problems.join("\n").should contain("bundle source_domain is 'other'")
          end
        end

        it "reports a role template file missing from provides" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            content = File.read(File.join(root, "package.yml"))
            File.write(File.join(root, "package.yml"), content.gsub("role_templates: [crm_sales]", "role_templates: []"))
            envelope = Archive.read_directory(root, verify_checksums: false)

            problems = Archive.validate(envelope)
            problems.join("\n").should contain("role_templates/crm_sales.yml is present but not listed")
          end
        end

        it "reports a suggested role referencing an unprovided template" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            File.write(File.join(root, "roles", "sales.yml"),
              "label: Sales\nlevel: 3\ntemplate_refs: [missing_template]\n")
            envelope = Archive.read_directory(root, verify_checksums: false)

            problems = Archive.validate(envelope)
            problems.join("\n").should contain("references 'missing_template', which the package does not provide")
          end
        end

        it "reports a suggested role with a missing level" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            File.write(File.join(root, "roles", "sales.yml"), "label: Sales\ntemplate_refs: [crm_sales]\n")
            envelope = Archive.read_directory(root, verify_checksums: false)

            problems = Archive.validate(envelope)
            problems.join("\n").should contain("roles/sales.yml: level must be an integer")
          end
        end

        it "reports an app without a dist build" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            File.delete(File.join(root, "apps", "pipeline-board", "dist", "index.html"))
            Dir.delete(File.join(root, "apps", "pipeline-board", "dist"))
            envelope = Archive.read_directory(root, verify_checksums: false)

            problems = Archive.validate(envelope)
            problems.join("\n").should contain("apps/pipeline-board/dist")
          end
        end

        it "reports a doctype file whose definition disagrees with its file name" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            File.write(File.join(root, "domains", "crm.facet-domain", "doctypes", "crm.Item.yml"),
              "content:\n  doctype: Task\n  domain: crm\n  fields: {}\nmeta:\n  parent_id: crm\n")
            envelope = Archive.read_directory(root, verify_checksums: false)

            problems = Archive.validate(envelope)
            problems.join("\n").should contain("doctypes/crm.Item: the definition declares doctype 'crm.Task'")
          end
        end

        it "reports a doctype file whose definition declares a foreign domain" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            File.write(File.join(root, "domains", "crm.facet-domain", "doctypes", "crm.Widget.yml"),
              "content:\n  doctype: Widget\n  domain: elsewhere\n  fields: {}\nmeta:\n  parent_id: crm\n")
            envelope = Archive.read_directory(root, verify_checksums: false)

            problems = Archive.validate(envelope)
            problems.join("\n").should contain("declares domain 'elsewhere'")
          end
        end

        it "reports an app grant to an undeclared doctype of a provided domain" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            File.write(File.join(root, "apps", "pipeline-board", "app.yml"),
              "title: Pipeline Board\ngrants:\n- target: crm.Nosuch\n  actions:\n  - name: read\n    required: true\n")
            envelope = Archive.read_directory(root, verify_checksums: false)

            problems = Archive.validate(envelope)
            problems.join("\n").should contain("grants target 'crm.Nosuch', but the 'crm' bundle does not declare this doctype")
          end
        end

        it "reports an app grant to a domain the package neither provides nor requires" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            File.write(File.join(root, "apps", "pipeline-board", "app.yml"),
              "title: Pipeline Board\ngrants:\n- target: ops.Setting\n  actions:\n  - name: read\n    required: true\n")
            envelope = Archive.read_directory(root, verify_checksums: false)

            problems = Archive.validate(envelope)
            problems.join("\n").should contain("grants target 'ops.Setting', which the package does not provide or require")
          end
        end

        it "accepts an app grant to a declared doctype and to a required domain" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            File.write(File.join(root, "apps", "pipeline-board", "app.yml"),
              "title: Pipeline Board\ngrants:\n- target: crm.Widget\n  actions:\n  - name: read\n    required: true\n")
            # The manifest requires iam, so a grant naming it resolves
            # against the installing instance — the build cannot, and
            # must not refuse it.
            File.write(File.join(root, "apps", "pipeline-board", "app.yml"),
              "title: Pipeline Board\ngrants:\n- target: crm.Widget\n  actions:\n  - name: read\n    required: true\n- target: iam.Account\n  actions:\n  - name: read\n    required: true\n")
            envelope = Archive.read_directory(root, verify_checksums: false)

            problems = Archive.validate(envelope)
            problems.select(&.starts_with?("apps/")).should be_empty
          end
        end

        it "reports seed rows for a domain the package does not provide" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            Dir.mkdir_p(File.join(root, "seed", "iam.Setting"))
            File.write(File.join(root, "seed", "iam.Setting", "s.yml"), "content: {}\nmeta: {}\n")
            envelope = Archive.read_directory(root, verify_checksums: false)

            problems = Archive.validate(envelope)
            problems.join("\n").should contain("seeds domain 'iam', which the package does not provide")
          end
        end

        it "reports several problems at once" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            FileUtils.rm_r(File.join(root, "domains", "crm.facet-domain"))
            FileUtils.rm_r(File.join(root, "apps", "pipeline-board", "dist"))
            envelope = Archive.read_directory(root, verify_checksums: false)

            problems = Archive.validate(envelope)
            problems.size.should be >= 2
          end
        end

        it "accepts a doctype file that agrees with its definition" do
          Package.with_pkg_tempdir do |root|
            Package.write_package_source(root)
            File.write(File.join(root, "domains", "crm.facet-domain", "doctypes", "crm.Item.yml"),
              "content:\n  doctype: Item\n  domain: crm\n  fields: {}\nmeta:\n  parent_id: crm\n")
            envelope = Archive.read_directory(root, verify_checksums: false)

            problems = Archive.validate(envelope)
            problems.select(&.starts_with?("domains/")).should be_empty
          end
        end
      end
    end
  end
end
