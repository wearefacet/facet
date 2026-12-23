# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"

require "../../src/package/manifest"

module Facet
  module Package
    # A minimal valid manifest — every spec below tweaks one field.
    def self.valid_manifest : String
      <<-YAML
      format: 1
      name: crm-b2b
      version: 1.2.0
      title: CRM for B2B
      summary: Companies, contacts, deals, pipeline.
      publisher: amplitude
      license: Apache-2.0
      facet: ">=0.3.0 <0.5.0"
      provides:
        domains: [crm]
        role_templates: [crm_sales, crm_manager]
        apps: [pipeline-board]
      requires:
        domains: [iam]
        packages: []
      YAML
    end
  end
end

module Facet
  module Package
    # Pure string parsing only: no PostgreSQL, Redis, or filesystem access.
    describe Manifest do
      describe ".parse" do
        it "parses the documented manifest shape" do
          manifest = Manifest.parse(valid_manifest)
          manifest.name.should eq("crm-b2b")
          manifest.version.should eq("1.2.0")
          manifest.title.should eq("CRM for B2B")
          manifest.summary.should eq("Companies, contacts, deals, pipeline.")
          manifest.publisher.should eq("amplitude")
          manifest.license.should eq("Apache-2.0")
          manifest.facet.should eq(">=0.3.0 <0.5.0")
          manifest.provides_domains.should eq(["crm"])
          manifest.provides_role_templates.should eq(["crm_sales", "crm_manager"])
          manifest.provides_apps.should eq(["pipeline-board"])
          manifest.requires_domains.should eq(["iam"])
          manifest.requires_packages.should be_empty
          manifest.migrates_from.should be_nil
        end

        it "defaults the optional sections to empty" do
          manifest = Manifest.parse(<<-YAML)
            format: 1
            name: crm-b2b
            version: 1.2.0
            title: CRM
            summary: Companies.
            publisher: amplitude
            license: Apache-2.0
            facet: ">=0.2.0"
            provides:
              domains: [crm]
            YAML
          manifest.provides_role_templates.should be_empty
          manifest.provides_apps.should be_empty
          manifest.requires_domains.should be_empty
          manifest.requires_packages.should be_empty
        end

        it "reads migrates_from when present" do
          manifest = Manifest.parse(valid_manifest.gsub("facet: \">=0.3.0 <0.5.0\"", "facet: \">=0.3.0\"\nmigrates_from: \">=1.0.0\""))
          manifest.migrates_from.should eq(">=1.0.0")
        end

        it "builds the {name}-{version}.facet-pkg file name" do
          Manifest.parse(valid_manifest).file_name.should eq("crm-b2b-1.2.0.facet-pkg")
        end
      end

      it "refuses an unknown format" do
        expect_raises(Package::Error, /unsupported manifest format 2/) do
          Manifest.parse(valid_manifest.sub("format: 1", "format: 2"))
        end

        # Case: refuses an unknown top-level field (a typo must not drop a requirement)
        expect_raises(Package::Error, /unknown manifest field\(s\): requres/) do
          Manifest.parse(valid_manifest + "\nrequres:\n  domains: [iam]\n")
        end
      end

      it "refuses an unknown provides field" do
        content = valid_manifest.sub("  domains: [crm]", "  domains: [crm]\n  widgets: [x]")
        expect_raises(Package::Error, /unknown provides field\(s\): widgets/) do
          Manifest.parse(content)
        end

        # Case: refuses an unknown requires field
        content = valid_manifest.sub("  packages: []", "  packages: []\n  widgets: [x]")
        expect_raises(Package::Error, /unknown requires field\(s\): widgets/) do
          Manifest.parse(content)
        end
      end

      it "refuses a name outside the grammar" do
        expect_raises(Package::Error, /invalid name 'Crm B2B'/) do
          Manifest.parse(valid_manifest.sub("name: crm-b2b", "name: Crm B2B"))
        end

        # Case: refuses a version outside the semver shape
        expect_raises(Package::Error, /invalid version '1\.2'/) do
          Manifest.parse(valid_manifest.sub("version: 1.2.0", "version: '1.2'"))
        end
      end

      it "refuses a facet range outside the grammar" do
        expect_raises(Package::Error, /facet: invalid version/) do
          Manifest.parse(valid_manifest.sub("facet: \">=0.3.0 <0.5.0\"", "facet: \">=0.3\""))
        end

        # Case: refuses a migrates_from outside the grammar
        content = valid_manifest + "\nmigrates_from: soon\n"
        expect_raises(Package::Error, /migrates_from: invalid version 'soon'/) do
          Manifest.parse(content)
        end
      end

      it "refuses empty provides.domains" do
        expect_raises(Package::Error, /provides\.domains must list at least one domain/) do
          Manifest.parse(valid_manifest.sub("  domains: [crm]", "  domains: []"))
        end

        # Case: refuses a missing provides section
        content = <<-YAML
          format: 1
          name: crm-b2b
          version: 1.2.0
          title: CRM
          summary: Companies.
          publisher: amplitude
          license: Apache-2.0
          facet: ">=0.2.0"
          YAML
        expect_raises(Package::Error, /missing the required mapping field: provides/) do
          Manifest.parse(content)
        end
      end

      it "refuses requires.packages (no package dependencies in v1)" do
        content = valid_manifest.sub("  packages: []", "  packages: [invoicing]")
        expect_raises(Package::Error, /requires\.packages must be empty in v1/) do
          Manifest.parse(content)
        end

        # Case: refuses a domain in both provides and requires
        content = valid_manifest.sub("  domains: [iam]", "  domains: [crm]")
        expect_raises(Package::Error, /crm appear in both provides\.domains and requires\.domains/) do
          Manifest.parse(content)
        end
      end

      it "refuses a missing required string field" do
        expect_raises(Package::Error, /missing the required string field: summary/) do
          Manifest.parse(valid_manifest.lines.reject(&.starts_with?("summary:")).join('\n'))
        end

        # Case: refuses a broken YAML document and names the path
        expect_raises(Package::Error, /package\.yml: line \d+/) do
          Manifest.parse("format: [unclosed\n", "package.yml")
        end
      end

      it "refuses a non-mapping manifest" do
        expect_raises(Package::Error, /must be a YAML mapping/) do
          Manifest.parse("- just\n- a list\n")
        end

        # Case: refuses a version field that YAML reads as a number
        expect_raises(Package::Error, /manifest field version must be a string \(got 1\.2\)/) do
          Manifest.parse(valid_manifest.sub("version: 1.2.0", "version: 1.2"))
        end
      end

      it "refuses a list field carrying a non-string" do
        expect_raises(Package::Error, /provides\.domains must contain only non-empty strings/) do
          Manifest.parse(valid_manifest.sub("domains: [crm]", "domains: [42]"))
        end
      end
    end
  end
end
