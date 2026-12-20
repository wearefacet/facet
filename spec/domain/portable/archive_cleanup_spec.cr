# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../../spec_helper"
require "file_utils"

require "../../../src/domain/portable/archive"

private class PortableArchiveCleanupCountingSource
  include Facet::Domain::Portable::Archive::DocumentSource

  getter close_calls : Int32 = 0

  def each_doctype(& : String ->) : Nil
  end

  def each_document(qualified : String, & : Facet::Domain::Portable::Archive::DocumentEntry ->) : Nil
  end

  def doctypes : Array(String)
    [] of String
  end

  def close : Nil
    @close_calls += 1
  end
end

private def with_cleanup_tempdir(& : String ->)
  path = File.join(Dir.tempdir, "facet-archive-cleanup-#{Random::Secure.hex(8)}")
  Dir.mkdir_p(path)
  begin
    yield path
  ensure
    FileUtils.rm_r(path) if Dir.exists?(path)
  end
end

private def cleanup_bundle(documents : Facet::Domain::Portable::Archive::DocumentSource? = nil) : Facet::Domain::Portable::Archive::Bundle
  entry = Facet::Domain::Portable::Archive::Entry.new(JSON.parse(%({})), JSON.parse(%({})))
  Facet::Domain::Portable::Archive::Bundle.new(
    source_domain: "test",
    exported_at: "2024-01-01T00:00:00Z",
    facet_version: "0.1.0",
    domain: entry,
    doctypes: [] of {doctype: String, entry: Facet::Domain::Portable::Archive::Entry},
    document_views: {} of String => Array({kind: String, entry: Facet::Domain::Portable::Archive::Entry}),
    collection_views: {} of String => Array(Facet::Domain::Portable::Archive::CollectionView),
    documents: documents || Facet::Domain::Portable::Archive::DocumentSource::Empty.new,
  )
end

private def cleanup_scratch_paths : Array(String)
  Dir.glob(File.join(Dir.tempdir, "*facet-domain-bundle-extract*")).sort!
end

describe "portable archive cleanup" do
  it "closes a bundle source only once through idempotent bundle cleanup" do
    source = PortableArchiveCleanupCountingSource.new
    bundle = cleanup_bundle(source)
    bundle.close
    bundle.close
    source.close_calls.should eq(1)
  end

  it "owns and removes tar scratch for a definition-only bundle" do
    with_cleanup_tempdir do |dir|
      path = File.join(dir, "bundle.tar.gz")
      Facet::Domain::Portable::Archive.write(cleanup_bundle, path)
      before = cleanup_scratch_paths
      loaded = Facet::Domain::Portable::Archive.read(path)
      created = cleanup_scratch_paths.reject { |scratch| before.includes?(scratch) }
      created.size.should eq(1)

      loaded.close
      loaded.close
      created.each { |scratch| Dir.exists?(scratch).should be_false }
    end
  end

  it "removes scratch after malformed zip and tar reads" do
    with_cleanup_tempdir do |dir|
      zip_path = File.join(dir, "bad.zip")
      File.write(zip_path, "PK\x03\x04bad")
      tar_path = File.join(dir, "bad.tar.gz")
      File.write(tar_path, "\x1f\x8bbad")
      deflate_path = File.join(dir, "bad-deflate.tar.gz")
      File.open(deflate_path, "wb") do |file|
        file.write(Bytes[0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xff, 0xff])
      end
      before = cleanup_scratch_paths

      3.times do
        expect_raises(Facet::Domain::Portable::Archive::Error) do
          Facet::Domain::Portable::Archive.read(zip_path)
        end
        expect_raises(Facet::Domain::Portable::Archive::Error) do
          Facet::Domain::Portable::Archive.read(tar_path)
        end
        expect_raises(Facet::Domain::Portable::Archive::Error) do
          Facet::Domain::Portable::Archive.read(deflate_path)
        end
      end
      cleanup_scratch_paths.should eq(before)
    end
  end
end
