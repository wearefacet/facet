# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../../spec_helper"
require "compress/gzip"
require "compress/zip"
require "file_utils"

require "../../../src/domain/portable/archive"

private def with_limit_tempdir(& : String ->)
  path = File.join(Dir.tempdir, "facet-archive-limits-#{Random::Secure.hex(8)}")
  Dir.mkdir_p(path)
  begin
    yield path
  ensure
    FileUtils.rm_r(path) if Dir.exists?(path)
  end
end

private def with_archive_limits(
  *,
  expanded_bytes : Int64? = nil,
  entries : Int32? = nil,
  metadata_bytes : Int64? = nil,
  document_entry_bytes : Int64? = nil,
  & : ->
)
  archive = Facet::Domain::Portable::Archive
  old_expanded = archive.max_expanded_bytes
  old_entries = archive.max_entries
  old_metadata = archive.max_metadata_bytes
  old_document = archive.max_document_entry_bytes
  begin
    archive.max_expanded_bytes = expanded_bytes if expanded_bytes
    archive.max_entries = entries if entries
    archive.max_metadata_bytes = metadata_bytes if metadata_bytes
    archive.max_document_entry_bytes = document_entry_bytes if document_entry_bytes
    yield
  ensure
    archive.max_expanded_bytes = old_expanded
    archive.max_entries = old_entries
    archive.max_metadata_bytes = old_metadata
    archive.max_document_entry_bytes = old_document
  end
end

private def portable_bundle_yml(format_version : Int32 = 2) : String
  "format_version: #{format_version}\nsource_domain: test\n" \
  "exported_at: \"2024-01-01T00:00:00Z\"\nfacet_version: 0.1.0\n"
end

private def portable_domain_entry(format_version : Int32 = 2) : String
  format_version >= 2 ? "content: {}\nmeta: {}\n" : %({"content":{},"meta":{}})
end

private def portable_document_line(id : String = "doc1", value : String = "one") : String
  %({"id":"#{id}","content":{"value":#{value.to_json}},"meta":{}})
end

private def write_minimal_directory(root : String, format_version : Int32 = 2) : Nil
  Dir.mkdir_p(root)
  File.write(File.join(root, "bundle.yml"), portable_bundle_yml(format_version))
  extension = format_version >= 2 ? "yml" : "json"
  File.write(File.join(root, "domain.#{extension}"), portable_domain_entry(format_version))
end

private def write_document_shard(root : String, lines : Array(String)) : String
  dir = File.join(root, "documents", "test.Widget")
  Dir.mkdir_p(dir)
  path = File.join(dir, "00000.jsonl")
  File.write(path, lines.join("\n") + "\n")
  path
end

private def write_zip_entries(path : String, entries : Array(Tuple(String, String))) : Nil
  Compress::Zip::Writer.open(path) do |zip|
    entries.each do |name, body|
      zip.add(name, IO::Memory.new(body))
    end
  end
end

private def zip_limits(path : String) : Tuple(Int32, Int64)
  Compress::Zip::File.open(path) do |zip|
    bytes = 0_i64
    zip.entries.each { |entry| bytes += entry.uncompressed_size.to_i64 }
    {zip.entries.size, bytes}
  end
end

private def tar_limits(path : String) : Facet::Domain::Portable::Archive::ExpansionBudget
  budget = Facet::Domain::Portable::Archive::ExpansionBudget.new(path, Int32::MAX, Int64::MAX)
  Facet::Domain::Portable::Archive::TarPreflight.check(path, budget, Int32::MAX.to_i64)
  budget
end

private def archive_scratch_paths : Array(String)
  Dir.glob(File.join(Dir.tempdir, "*facet-domain-bundle-extract*")).sort!
end

private def write_spec_octal(header : Bytes, offset : Int32, length : Int32, value : Int64) : Nil
  raw = value.to_s(base: 8).rjust(length - 1, '0')
  raw.to_slice.each_with_index { |byte, index| header[offset + index] = byte }
  header[offset + length - 1] = 0_u8
end

private def spec_tar_header(name : String, size : Int32, type : UInt8) : Bytes
  raise "Spec tar name is too long" if name.bytesize > 100
  header = Bytes.new(512, 0_u8)
  name.to_slice.each_with_index { |byte, index| header[index] = byte }
  write_spec_octal(header, 100, 8, 0o644_i64)
  write_spec_octal(header, 108, 8, 0_i64)
  write_spec_octal(header, 116, 8, 0_i64)
  write_spec_octal(header, 124, 12, size.to_i64)
  write_spec_octal(header, 136, 12, 0_i64)
  header[156] = type
  "ustar".to_slice.each_with_index { |byte, index| header[257 + index] = byte }
  header[263] = '0'.ord.to_u8
  header[264] = '0'.ord.to_u8
  8.times { |index| header[148 + index] = ' '.ord.to_u8 }
  checksum = 0
  header.each { |byte| checksum += byte.to_i }
  raw = checksum.to_s(base: 8).rjust(6, '0')
  raw.to_slice.each_with_index { |byte, index| header[148 + index] = byte }
  header[154] = 0_u8
  header[155] = ' '.ord.to_u8
  header
end

private def write_spec_tar(path : String, entries : Array(Tuple(String, String, UInt8))) : Nil
  File.open(path, "wb") do |file|
    gzip = Compress::Gzip::Writer.new(file)
    entries.each do |name, body, type|
      gzip.write(spec_tar_header(name, body.bytesize, type))
      gzip.write(body.to_slice)
      padding = (512 - body.bytesize % 512) % 512
      gzip.write(Bytes.new(padding, 0_u8)) if padding > 0
    end
    gzip.write(Bytes.new(1024, 0_u8))
    gzip.close
  end
end

private def spec_write_uint(bytes : Bytes, offset : Int32, value : UInt64, size : Int32) : Nil
  size.times do |index|
    bytes[offset + index] = ((value >> (index * 8)) & 0xff).to_u8
  end
end

private def write_spec_zip64_end(path : String, entries : UInt64) : Nil
  bytes = Bytes.new(98, 0_u8)
  Bytes[0x50, 0x4b, 0x06, 0x06].each_with_index { |byte, index| bytes[index] = byte }
  spec_write_uint(bytes, 4, 44_u64, 8)
  spec_write_uint(bytes, 32, entries, 8)
  Bytes[0x50, 0x4b, 0x06, 0x07].each_with_index { |byte, index| bytes[56 + index] = byte }
  spec_write_uint(bytes, 64, 0_u64, 8)
  spec_write_uint(bytes, 72, 1_u64, 4)
  Bytes[0x50, 0x4b, 0x05, 0x06].each_with_index { |byte, index| bytes[76 + index] = byte }
  spec_write_uint(bytes, 86, UInt16::MAX.to_u64, 2)
  File.open(path, "wb", &.write(bytes))
end

private def write_spec_eocd(path : String, entries : UInt64, comment_size : UInt64 = 0_u64) : Nil
  bytes = Bytes.new(22, 0_u8)
  Bytes[0x50, 0x4b, 0x05, 0x06].each_with_index { |byte, index| bytes[index] = byte }
  spec_write_uint(bytes, 8, entries, 2)
  spec_write_uint(bytes, 10, entries, 2)
  spec_write_uint(bytes, 20, comment_size, 2)
  File.open(path, "wb", &.write(bytes))
end

private def write_spec_eocd_with_comment(path : String, comment : Bytes) : Nil
  bytes = Bytes.new(22 + comment.size, 0_u8)
  Bytes[0x50, 0x4b, 0x05, 0x06].each_with_index { |byte, index| bytes[index] = byte }
  spec_write_uint(bytes, 20, comment.size.to_u64, 2)
  comment.each_with_index { |byte, index| bytes[22 + index] = byte }
  File.open(path, "wb", &.write(bytes))
end

private def write_spec_eocd_at_distance(path : String, distance : Int32, entries : UInt64) : Nil
  bytes = Bytes.new(distance, 0_u8)
  Bytes[0x50, 0x4b, 0x05, 0x06].each_with_index { |byte, index| bytes[index] = byte }
  spec_write_uint(bytes, 8, entries, 2)
  spec_write_uint(bytes, 10, entries, 2)
  spec_write_uint(bytes, 20, (distance - 22).to_u64, 2)
  File.open(path, "wb", &.write(bytes))
end

describe "portable archive resource limits" do
  it "accepts maximum integer byte limits without probe overflow" do
    io = Facet::Domain::Portable::Archive::LimitedIO.new(
      IO::Memory.new("abc"), Int64::MAX, "memory", "entry"
    )
    io.gets_to_end.should eq("abc")
    budget = Facet::Domain::Portable::Archive::ExpansionBudget.new("memory", 1, Int64::MAX)
    budget.copy(IO::Memory.new("abc"), "entry").should eq(3_i64)
  end

  it "refuses a zip over the shared expanded-byte budget and removes scratch" do
    with_limit_tempdir do |dir|
      path = File.join(dir, "bundle.zip")
      line = portable_document_line(value: "x" * 1024)
      write_zip_entries(path, [
        {"bundle.yml", portable_bundle_yml},
        {"domain.yml", portable_domain_entry},
        {"documents/test.Widget/00000.jsonl", line + "\n"},
      ])
      base = portable_bundle_yml.bytesize + portable_domain_entry.bytesize
      before = archive_scratch_paths

      with_archive_limits(expanded_bytes: base.to_i64 + 8, entries: 20, metadata_bytes: 4096_i64) do
        ex = expect_raises(Facet::Domain::Portable::Archive::Error, /expanded archive exceeds/) do
          Facet::Domain::Portable::Archive.read(path)
        end
        ex.message.to_s.should contain("documents/test.Widget/00000.jsonl")
      end
      archive_scratch_paths.should eq(before)
    end
  end

  it "refuses a tarball over the shared expanded-byte budget before extraction" do
    with_limit_tempdir do |dir|
      root = File.join(dir, "root")
      write_minimal_directory(root)
      write_document_shard(root, [portable_document_line(value: "x" * 1024)])
      path = File.join(dir, "bundle.tar.gz")
      Facet::Domain::Portable::Archive.finalize_tar_tree(root, path)
      base = portable_bundle_yml.bytesize + portable_domain_entry.bytesize
      before = archive_scratch_paths

      with_archive_limits(expanded_bytes: base.to_i64 + 8, entries: 20, metadata_bytes: 4096_i64) do
        ex = expect_raises(Facet::Domain::Portable::Archive::Error, /expanded archive exceeds/) do
          Facet::Domain::Portable::Archive.read(path)
        end
        ex.message.to_s.should contain("00000.jsonl")
      end
      archive_scratch_paths.should eq(before)
    end
  end

  it "refuses zip and tar entry counts above the shared cap" do
    with_limit_tempdir do |dir|
      zip_path = File.join(dir, "bundle.zip")
      write_zip_entries(zip_path, [
        {"bundle.yml", portable_bundle_yml},
        {"domain.yml", portable_domain_entry},
        {"extra.yml", "content: {}\nmeta: {}\n"},
      ])
      root = File.join(dir, "root")
      write_minimal_directory(root)
      tar_path = File.join(dir, "bundle.tar.gz")
      Facet::Domain::Portable::Archive.finalize_tar_tree(root, tar_path)

      with_archive_limits(entries: 2, expanded_bytes: 1_000_000_i64, metadata_bytes: 4096_i64) do
        expect_raises(Facet::Domain::Portable::Archive::Error, /entry count exceeds/) do
          Facet::Domain::Portable::Archive.read(zip_path)
        end
        expect_raises(Facet::Domain::Portable::Archive::Error, /entry count exceeds/) do
          Facet::Domain::Portable::Archive.read(tar_path)
        end
      end
    end
  end

  it "rejects zip64 count 100 at max 100 when the legacy count is 65,535" do
    with_limit_tempdir do |dir|
      path = File.join(dir, "zip64.zip")
      write_spec_zip64_end(path, 100_u64)
      # Crystal allocates from the legacy count. The smaller ZIP64 count
      # must not make this archive pass a lower cap.
      expect_raises(Facet::Domain::Portable::Archive::Error, /entry count exceeds/) do
        Facet::Domain::Portable::Archive::ZipPreflight.check_entry_count(path, 100)
      end
      Facet::Domain::Portable::Archive::ZipPreflight.check_entry_count(path, UInt16::MAX.to_i32)
    end
  end

  it "refuses an EOCD signature with an invalid comment layout" do
    with_limit_tempdir do |dir|
      path = File.join(dir, "invalid-comment.zip")
      write_spec_eocd(path, 0_u64, comment_size: 1_u64)

      expect_raises(Facet::Domain::Portable::Archive::Error, /invalid zip end record/) do
        Facet::Domain::Portable::Archive::ZipPreflight.check_entry_count(path, 100)
      end
    end
  end

  it "refuses an EOCD signature with uncounted trailing data" do
    with_limit_tempdir do |dir|
      path = File.join(dir, "trailing-data.zip")
      write_spec_eocd(path, 0_u64)
      File.open(path, "ab", &.write(Bytes[0_u8]))

      expect_raises(Facet::Domain::Portable::Archive::Error, /invalid zip end record/) do
        Facet::Domain::Portable::Archive::ZipPreflight.check_entry_count(path, 100)
      end
    end
  end

  it "refuses a truncated EOCD signature" do
    with_limit_tempdir do |dir|
      path = File.join(dir, "truncated-eocd.zip")
      File.open(path, "wb", &.write(Bytes[0x50, 0x4b, 0x05, 0x06]))

      expect_raises(Facet::Domain::Portable::Archive::Error, /invalid zip end record/) do
        Facet::Domain::Portable::Archive::ZipPreflight.check_entry_count(path, 100)
      end
    end
  end

  it "refuses a fake later EOCD inside a real comment with trailing bytes" do
    with_limit_tempdir do |dir|
      path = File.join(dir, "later-eocd-comment.zip")
      comment = Bytes.new(30, 0_u8)
      Bytes[0x50, 0x4b, 0x05, 0x06].each_with_index do |byte, index|
        comment[4 + index] = byte
      end
      write_spec_eocd_with_comment(path, comment)

      expect_raises(Facet::Domain::Portable::Archive::Error, /invalid zip end record/) do
        Facet::Domain::Portable::Archive::ZipPreflight.check_entry_count(path, 100)
      end
    end
  end

  it "matches the stdlib 65 * 1024 search window" do
    with_limit_tempdir do |dir|
      {
        {65_536, /entry count exceeds/},
        {65_537, /entry count exceeds/},
        {65_558, /invalid zip end record/},
        {66_560, /invalid zip end record/},
      }.each do |distance, message|
        path = File.join(dir, "eocd-at-#{distance}.zip")
        write_spec_eocd_at_distance(path, distance, 100_u64)
        expect_raises(Facet::Domain::Portable::Archive::Error, message) do
          Facet::Domain::Portable::Archive::ZipPreflight.check_entry_count(path, 99)
        end
      end

      outside_path = File.join(dir, "eocd-at-66561.zip")
      write_spec_eocd_at_distance(outside_path, 66_561, 100_u64)
      Facet::Domain::Portable::Archive::ZipPreflight.check_entry_count(outside_path, 99)
    end
  end

  it "accepts exact classic and zip64 preflight boundaries" do
    with_limit_tempdir do |dir|
      classic_path = File.join(dir, "classic.zip")
      write_zip_entries(classic_path, [{"one.yml", "one"}, {"two.yml", "two"}])
      classic_count, _ = zip_limits(classic_path)
      Facet::Domain::Portable::Archive::ZipPreflight.check_entry_count(classic_path, classic_count)

      zip64_path = File.join(dir, "zip64-boundary.zip")
      write_spec_zip64_end(zip64_path, UInt16::MAX.to_u64)
      Facet::Domain::Portable::Archive::ZipPreflight.check_entry_count(zip64_path, UInt16::MAX.to_i32)
    end
  end

  it "accepts a zip exactly at its entry and expanded-byte limits" do
    with_limit_tempdir do |dir|
      path = File.join(dir, "bundle.zip")
      line = portable_document_line
      write_zip_entries(path, [
        {"bundle.yml", portable_bundle_yml},
        {"domain.yml", portable_domain_entry},
        {"documents/test.Widget/00000.jsonl", line + "\n"},
      ])
      count, bytes = zip_limits(path)

      with_archive_limits(
        expanded_bytes: bytes,
        entries: count,
        metadata_bytes: 4096_i64,
        document_entry_bytes: line.bytesize.to_i64
      ) do
        loaded = Facet::Domain::Portable::Archive.read(path)
        begin
          loaded.source_domain.should eq("test")
          loaded.documents["test.Widget"].map(&.id).should eq(["doc1"])
        ensure
          loaded.close
          loaded.close
        end
      end
    end
  end

  it "accepts a tarball exactly at its entry and expanded-byte limits" do
    with_limit_tempdir do |dir|
      root = File.join(dir, "root")
      write_minimal_directory(root)
      line = portable_document_line
      write_document_shard(root, [line])
      path = File.join(dir, "bundle.tar.gz")
      Facet::Domain::Portable::Archive.finalize_tar_tree(root, path)
      budget = tar_limits(path)
      before = archive_scratch_paths

      with_archive_limits(
        expanded_bytes: budget.bytes,
        entries: budget.entries,
        metadata_bytes: 4096_i64,
        document_entry_bytes: line.bytesize.to_i64
      ) do
        loaded = Facet::Domain::Portable::Archive.read(path)
        begin
          loaded.documents["test.Widget"].map(&.id).should eq(["doc1"])
        ensure
          loaded.close
        end
      end
      archive_scratch_paths.should eq(before)
    end
  end

  it "keeps zip path traversal refusals before extraction" do
    with_limit_tempdir do |dir|
      path = File.join(dir, "unsafe.zip")
      write_zip_entries(path, [{"../escape.yml", "bad"}])
      before = archive_scratch_paths
      expect_raises(Facet::Domain::Portable::Archive::Error, /Unsafe zip entry name/) do
        Facet::Domain::Portable::Archive.read(path)
      end
      File.exists?(File.join(dir, "escape.yml")).should be_false
      archive_scratch_paths.should eq(before)
    end
  end

  it "keeps tar path traversal refusals before extraction" do
    with_limit_tempdir do |dir|
      path = File.join(dir, "unsafe.tar.gz")
      write_spec_tar(path, [{"../escape.yml", "bad", '0'.ord.to_u8}])
      expect_raises(Facet::Domain::Portable::Archive::Error, /Unsafe tar entry name/) do
        Facet::Domain::Portable::Archive.read(path)
      end
      File.exists?(File.join(dir, "escape.yml")).should be_false
    end
  end

  it "reads GNU long-name tar entries" do
    with_limit_tempdir do |dir|
      wrapper = "a" * 120
      container = File.join(dir, "container")
      root = File.join(container, wrapper)
      write_minimal_directory(root)
      path = File.join(dir, "long.tar.gz")
      Facet::Domain::Portable::Archive.finalize_tar_tree(container, path)

      loaded = Facet::Domain::Portable::Archive.read(path)
      begin
        loaded.source_domain.should eq("test")
      ensure
        loaded.close
      end
    end
  end

  it "reads safe internal tar links" do
    with_limit_tempdir do |dir|
      root = File.join(dir, "root")
      write_minimal_directory(root)
      File.symlink("domain.yml", File.join(root, "alias.yml"))
      File.link(File.join(root, "domain.yml"), File.join(root, "hard.yml"))
      path = File.join(dir, "links.tar.gz")
      Facet::Domain::Portable::Archive.finalize_tar_tree(root, path)

      loaded = Facet::Domain::Portable::Archive.read(path)
      begin
        loaded.source_domain.should eq("test")
      ensure
        loaded.close
      end
    end
  end

  it "refuses a tar link that escapes the extraction root" do
    with_limit_tempdir do |dir|
      root = File.join(dir, "root")
      write_minimal_directory(root)
      File.symlink("../../etc/passwd", File.join(root, "escape"))
      path = File.join(dir, "unsafe-link.tar.gz")
      Facet::Domain::Portable::Archive.finalize_tar_tree(root, path)

      expect_raises(Facet::Domain::Portable::Archive::Error, /tar link/) do
        Facet::Domain::Portable::Archive.read(path)
      end
    end
  end

  it "refuses oversized YAML metadata with its path and line" do
    with_limit_tempdir do |root|
      write_minimal_directory(root)
      domain = File.join(root, "domain.yml")
      File.write(domain, "content: {value: \"#{"x" * 256}\"}\nmeta: {}\n")
      limit = File.size(File.join(root, "bundle.yml"))

      with_archive_limits(metadata_bytes: limit) do
        ex = expect_raises(Facet::Domain::Portable::Archive::Error, /domain\.yml: line 1/) do
          Facet::Domain::Portable::Archive.read(root)
        end
        ex.message.to_s.should contain("#{limit}-byte limit")
      end
    end
  end

  it "refuses oversized legacy JSON metadata with its path and line" do
    with_limit_tempdir do |root|
      write_minimal_directory(root, 1)
      domain = File.join(root, "domain.json")
      File.write(domain, %({"content":{"value":"#{"x" * 256}"},"meta":{}}))
      limit = File.size(File.join(root, "bundle.yml"))

      with_archive_limits(metadata_bytes: limit) do
        ex = expect_raises(Facet::Domain::Portable::Archive::Error, /domain\.json: line 1/) do
          Facet::Domain::Portable::Archive.read(root)
        end
        ex.message.to_s.should contain("#{limit}-byte limit")
      end
    end
  end

  it "refuses an over-limit JSONL line before it yields a document" do
    with_limit_tempdir do |root|
      write_minimal_directory(root)
      line = portable_document_line(value: "x" * 128)
      shard = write_document_shard(root, [line])
      loaded = with_archive_limits(document_entry_bytes: line.bytesize.to_i64 - 1) do
        Facet::Domain::Portable::Archive.read(root)
      end
      begin
        rows = [] of String
        ex = expect_raises(Facet::Domain::Portable::Archive::Error, /line 1/) do
          loaded.documents.each_document("test.Widget") { |doc| rows << doc.id }
        end
        ex.message.to_s.should contain(shard)
        ex.message.to_s.should contain("document entry exceeds")
        rows.should be_empty
      ensure
        loaded.close
      end
    end
  end

  it "accepts a JSONL line exactly at the document-entry limit" do
    with_limit_tempdir do |root|
      write_minimal_directory(root)
      line = portable_document_line
      write_document_shard(root, [line])
      loaded = with_archive_limits(document_entry_bytes: line.bytesize.to_i64) do
        Facet::Domain::Portable::Archive.read(root)
      end
      begin
        loaded.documents["test.Widget"].map(&.id).should eq(["doc1"])
      ensure
        loaded.close
      end
    end
  end

  it "names the second JSONL line when that entry is over the limit" do
    with_limit_tempdir do |root|
      write_minimal_directory(root)
      first = portable_document_line("doc1", "ok")
      second = portable_document_line("doc2", "x" * 128)
      write_document_shard(root, [first, second])
      loaded = with_archive_limits(document_entry_bytes: first.bytesize.to_i64) do
        Facet::Domain::Portable::Archive.read(root)
      end
      begin
        expect_raises(Facet::Domain::Portable::Archive::Error, /00000\.jsonl: line 2/) do
          loaded.documents.each_document("test.Widget") { |_| }
        end
      ensure
        loaded.close
      end
    end
  end

  it "applies the document-entry cap to per-file YAML and legacy JSON" do
    with_limit_tempdir do |dir|
      yaml_root = File.join(dir, "yaml")
      write_minimal_directory(yaml_root)
      yaml_dir = File.join(yaml_root, "documents", "test.Widget")
      Dir.mkdir_p(yaml_dir)
      File.write(File.join(yaml_dir, "doc1.yml"), "content: {value: \"#{"x" * 128}\"}\nmeta: {}\n")
      json_root = File.join(dir, "json")
      write_minimal_directory(json_root, 1)
      json_dir = File.join(json_root, "documents", "test.Widget")
      Dir.mkdir_p(json_dir)
      File.write(File.join(json_dir, "doc1.json"), %({"content":{"value":"#{"x" * 128}"},"meta":{}}))

      with_archive_limits(document_entry_bytes: 32_i64, metadata_bytes: 4096_i64) do
        [yaml_root, json_root].each do |root|
          loaded = Facet::Domain::Portable::Archive.read(root)
          begin
            expect_raises(Facet::Domain::Portable::Archive::Error, /doc1\.(yml|json): line 1/) do
              loaded.documents.each_document("test.Widget") { |_| }
            end
          ensure
            loaded.close
          end
        end
      end
    end
  end

  it "coordinates the zip archive budget with the independent document-entry cap" do
    with_limit_tempdir do |dir|
      path = File.join(dir, "bundle.zip")
      line = portable_document_line(value: "x" * 128)
      write_zip_entries(path, [
        {"bundle.yml", portable_bundle_yml},
        {"domain.yml", portable_domain_entry},
        {"documents/test.Widget/00000.jsonl", line + "\n"},
      ])
      count, bytes = zip_limits(path)
      loaded = with_archive_limits(
        expanded_bytes: bytes,
        entries: count,
        metadata_bytes: 4096_i64,
        document_entry_bytes: line.bytesize.to_i64 - 1
      ) do
        Facet::Domain::Portable::Archive.read(path)
      end
      begin
        expect_raises(Facet::Domain::Portable::Archive::Error, /line 1.*document entry exceeds/) do
          loaded.documents.each_document("test.Widget") { |_| }
        end
      ensure
        loaded.close
      end
    end
  end
end
