# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "csv"
require "json"
require "../config"
require "../database"
require "../rbac"
require "../doctype/definition_store"
require "../util/script_helpers"
require "./artifacts"
require "./csv_serializer"
require "./import"
require "./manifest"

module Facet
  module ImportExport
    # Import staging for the HTTP import route. The request spools to a
    # temporary file under the existing byte cap. Pull parsers check the file
    # structure and write one sequential manifest entry per row. Artifact
    # staging starts only after the whole file passes the structure and row
    # caps. No cell decode happens here.
    module Staging
      record BodyError, status : Int32, message : String

      # One spooled request body. Its name is unlinked after the spool, so a
      # failure before staging leaves no directory entry. The open descriptor
      # stays readable. Staging closes it on every return path.
      class SpooledBody
        getter file : File

        def initialize(@file : File)
          @closed = false
        end

        def path : String
          @file.path
        end

        def json_array_shape? : Bool
          @file.rewind
          buffer = Bytes.new(4096)
          while (read = @file.read(buffer)) > 0
            buffer[0, read].each do |byte|
              next if byte == 0x20_u8 || byte == 0x09_u8 || byte == 0x0a_u8 || byte == 0x0d_u8
              return byte == '['.ord.to_u8
            end
          end
          false
        ensure
          @file.rewind
        end

        def close : Nil
          return if @closed
          @closed = true
          @file.close rescue nil
          File.delete?(@file.path)
        end
      end

      # `413` when the upload exceeds `artifact.max_upload_bytes` — the
      # same status and message the upload routes answer. The reader writes
      # bounded chunks to a temporary file, never a full request `String`.
      #
      # Once the cap is crossed the body is drained and discarded up to a
      # hard ceiling before the 413 is returned. This keeps the edge from
      # turning a half-read upstream exchange into a 502. A body past the
      # hard ceiling is not drained: the connection closes instead.
      def self.read_capped_body(env, temp_dir : String = Dir.tempdir) : SpooledBody | BodyError
        max_bytes = Config.instance.artifact.max_upload_bytes
        hard_ceiling = max_bytes * 2

        io = env.request.body
        return BodyError.new(422, "Import requires a request body") if io.nil?

        tempfile = File.tempfile("facet-import", nil, dir: temp_dir)
        begin
          over_cap = false
          buffer = Bytes.new(65_536)
          total = 0_i64
          loop do
            read = io.read(buffer)
            break if read == 0
            total += read
            if total > max_bytes
              over_cap = true
              return spool_error(tempfile, "Upload exceeds the maximum allowed size (#{max_bytes} bytes)") if total > hard_ceiling
              next
            end
            tempfile.write(buffer[0, read])
          end

          if over_cap
            return spool_error(tempfile, "Upload exceeds the maximum allowed size (#{max_bytes} bytes)")
          end

          tempfile.flush
          tempfile.rewind
          File.delete?(tempfile.path)
          SpooledBody.new(tempfile)
        rescue ex
          cleanup_tempfile(tempfile)
          raise ex
        end
      end

      private def self.spool_error(tempfile : File, message : String) : BodyError
        cleanup_tempfile(tempfile)
        BodyError.new(413, message)
      end

      private def self.cleanup_tempfile(tempfile : File) : Nil
        tempfile.close rescue nil
        File.delete?(tempfile.path)
      end

      # Detects the format without reading the spooled file into memory.
      # A refused upload closes its temporary file. A detected upload stays
      # open for `stage_import`, which closes it.
      def self.detect_format(env, body : SpooledBody) : String?
        content_type = env.request.headers["Content-Type"]?.try(&.split(';').first?.try(&.strip))
        format = if explicit = env.params.query["format"]?
                   Document::Import::FORMATS.includes?(explicit) ? explicit : nil
                 elsif content_type == "text/csv"
                   "csv"
                 elsif content_type == "application/json"
                   "json"
                 elsif body.json_array_shape?
                   "json"
                 end
        body.close if format.nil?
        format
      rescue ex
        body.close
        raise ex
      end

      # One staged import run. Both artifacts are ownerless rows
      # (`ImportExport::Artifacts.put`); `row_count` feeds the `202` body.
      record StagedResult,
        file_artifact : ImportExport::Artifacts::Put,
        manifest_artifact : ImportExport::Artifacts::Put,
        row_count : Int32

      # A structural parse failure with its HTTP status. Message carries
      # the row number when one is attributable.
      private record StructuralError, status : Int32, message : String

      # Stages a spooled request and closes it on success or failure.
      def self.stage_import(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        format : String,
        body : SpooledBody,
        temp_dir : String = Dir.tempdir,
      ) : ServiceError | StagedResult
        begin
          stage_import_io(db, domain, doc_type, format, body.file, temp_dir)
        ensure
          body.close
        end
      end

      # Compatibility form for callers that already hold the upload text.
      def self.stage_import(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        format : String,
        file_text : String,
        temp_dir : String = Dir.tempdir,
      ) : ServiceError | StagedResult
        stage_import_io(db, domain, doc_type, format, IO::Memory.new(file_text), temp_dir)
      end

      # Stages a rewindable upload IO. The caller owns this IO.
      def self.stage_import(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        format : String,
        file : IO,
        temp_dir : String = Dir.tempdir,
      ) : ServiceError | StagedResult
        stage_import_io(db, domain, doc_type, format, file, temp_dir)
      end

      private def self.stage_import_io(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        format : String,
        file : IO,
        temp_dir : String,
      ) : ServiceError | StagedResult
        defn = Doctype::DefinitionStore.fetch(db, "#{domain}.#{doc_type}")
        if defn.nil?
          return ServiceError.new(404, "Unknown doctype: #{domain}.#{doc_type}")
        end
        if defn.member_of
          return ServiceError.new(422, "Document '#{doc_type}' belongs to '#{defn.member_of}'; import it through the parent's route")
        end
        if defn.sidecar
          return ServiceError.new(422, "Sidecar doctypes cannot be imported through the flat route")
        end

        manifest_file = File.tempfile("facet-import-manifest", nil, dir: temp_dir)
        begin
          writer = Manifest::Writer.new(manifest_file)
          row_count = structural_parse(format, file, defn, writer)
          return ServiceError.new(row_count.status, row_count.message) if row_count.is_a?(StructuralError)
          writer.finish(row_count)

          file.rewind
          file_artifact = ImportExport::Artifacts.put(
            db, file,
            "#{domain}.#{doc_type}.#{format}",
            format == "csv" ? "text/csv" : "application/json",
          )
          manifest_artifact = ImportExport::Artifacts.put(
            db, manifest_file,
            "#{domain}.#{doc_type}.manifest.seq",
            "application/octet-stream",
          )

          StagedResult.new(
            file_artifact: file_artifact,
            manifest_artifact: manifest_artifact,
            row_count: row_count,
          )
        ensure
          cleanup_tempfile(manifest_file)
        end
      end

      # Parses the file structure and writes the row→id manifest. The id
      # comes from the row, or a generated ULID when absent. The row cap is
      # checked before artifact staging and before any cell decode.
      private def self.structural_parse(
        format : String,
        file : IO,
        defn : Doctype::DoctypeDefinition,
        writer : Manifest::Writer,
      ) : Int32 | StructuralError
        if format == "csv"
          structural_parse_csv(file, defn, writer)
        else
          structural_parse_json(file, writer)
        end
      end

      private def self.structural_parse_csv(
        file : IO,
        defn : Doctype::DoctypeDefinition,
        writer : Manifest::Writer,
      ) : Int32 | StructuralError
        parser = CSV::Parser.new(file)
        headers = parser.next_row
        return StructuralError.new(422, "CSV file carries no header row") if headers.nil?

        headers = headers.uniq!
        # Import accepts every declared field regardless of field visibility.
        # The write plane refuses an invisible write later.
        expected = Facet::ImportExport::CsvSerializer.declared_header(defn)
        unknown = (headers - expected - ["id"])
        return StructuralError.new(422, "CSV header carries unknown column(s): #{unknown.join(", ")}") unless unknown.empty?

        id_index = headers.index("id")
        limit = Config.instance.import_export.max_import_rows
        row_count = 0
        while cells = parser.next_row
          row_count += 1
          return row_cap_error(limit) if row_count > limit
          return StructuralError.new(422, "row #{row_count}: has #{cells.size} cells but the header declares #{headers.size} columns") if cells.size != headers.size

          raw_id = id_index ? cells[id_index]? : ""
          has_id = !raw_id.to_s.empty?
          writer.add(has_id ? raw_id.to_s : Facet::Util::ScriptHelpers.ulid, has_id)
        end
        row_count
      rescue ex : CSV::MalformedCSVError
        StructuralError.new(422, "Malformed CSV: #{ex.message}")
      end

      private def self.structural_parse_json(
        file : IO,
        writer : Manifest::Writer,
      ) : Int32 | StructuralError
        pull = JSON::PullParser.new(file)
        if pull.kind.eof?
          pull.read_begin_array
        elsif !pull.kind.begin_array?
          JSON::Any.new(pull)
          return json_trailing_error(pull) || StructuralError.new(422, "JSON file must be an array of rows")
        end
        pull.read_begin_array

        limit = Config.instance.import_export.max_import_rows
        row_count = 0
        until pull.kind.end_array?
          row_count += 1
          return row_cap_error(limit) if row_count > limit

          element = JSON::Any.new(pull)
          obj = element.as_h?
          return StructuralError.new(422, "row #{row_count}: must be a JSON object") if obj.nil?

          raw_id = obj["id"]?.try(&.as_s?)
          has_id = !(raw_id.nil? || raw_id.empty?)
          writer.add(has_id ? raw_id.as(String) : Facet::Util::ScriptHelpers.ulid, has_id)
        end
        pull.read_end_array
        if trailing_error = json_trailing_error(pull)
          return trailing_error
        end
        row_count
      rescue ex : JSON::ParseException
        StructuralError.new(422, "Malformed JSON: #{ex.message}")
      end

      private def self.json_trailing_error(pull : JSON::PullParser) : StructuralError?
        return nil if pull.kind.eof?
        JSON::Any.new(pull)
        StructuralError.new(422, "Malformed JSON: unexpected trailing content")
      end

      private def self.row_cap_error(limit : Int32) : StructuralError
        StructuralError.new(
          422,
          "the file carries more than #{limit} rows; the configured import limit is #{limit} rows (import_export.max_import_rows)",
        )
      end
    end

    module Routes
      # Keeps the existing route call path on the spooled representation.
      # The string overload remains for compatibility.
      private def self.detect_format(env, body : Staging::SpooledBody) : String?
        Staging.detect_format(env, body)
      end
    end
  end
end
