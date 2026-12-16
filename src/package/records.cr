# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"

require "../database"
require "../error"

module Facet
  module Package
    # The `core.InstalledPackage` reader shared by the upgrade and
    # uninstall services. One live record per installed package, id
    # `core.InstalledPackage.{name}`.
    module Records
      # One installed package, parsed from its projection content.
      record Installed,
        name : String,
        version : String,
        publisher : String,
        installed_at : String,
        installed_by : String,
        upgraded_at : String?,
        domain_map : Hash(String, String),
        surfaces : Array(JSON::Any),
        status : String

      # The live record for `name`, or `nil` when the package is not
      # installed (or its row was deleted).
      def self.find(db : DB::Connection, name : String) : Installed?
        content = db.query_one?("SELECT content FROM projections " \
                                "WHERE domain = 'core' AND doc_type = 'InstalledPackage' AND id = $1 " \
                                "AND deleted_at IS NULL",
          "core.InstalledPackage.#{name}",
          as: JSON::Any,
        )
        return nil unless content
        parse(content)
      end

      # Every live record, as `{name => {version, status}}` — the
      # catalog route marks the index entries with it.
      def self.installed_index(db : DB::Connection) : Hash(String, {version: String, status: String})
        index = {} of String => {version: String, status: String}
        db.query_all(
          "SELECT content FROM projections " \
          "WHERE domain = 'core' AND doc_type = 'InstalledPackage' AND deleted_at IS NULL",
          as: JSON::Any,
        ).each do |content|
          installed = parse(content)
          index[installed.name] = {version: installed.version, status: installed.status}
        end
        index
      end

      private def self.parse(content : JSON::Any) : Installed
        h = content.as_h? || {} of String => JSON::Any
        domain_map = {} of String => String
        h["domain_map"]?.try(&.as_h?).try do |map|
          map.each do |provided, target|
            domain_map[provided] = target.as_s if target.as_s?
          end
        end
        surfaces = h["surfaces"]?.try(&.as_a?) || [] of JSON::Any
        Installed.new(
          name: h["name"]?.try(&.as_s?) || "",
          version: h["package_version"]?.try(&.as_s?) || "",
          publisher: h["publisher"]?.try(&.as_s?) || "",
          installed_at: h["installed_at"]?.try(&.as_s?) || "",
          installed_by: h["installed_by"]?.try(&.as_s?) || "",
          upgraded_at: h["upgraded_at"]?.try(&.as_s?),
          domain_map: domain_map,
          surfaces: surfaces,
          status: h["status"]?.try(&.as_s?) || "installed",
        )
      end
    end
  end
end
