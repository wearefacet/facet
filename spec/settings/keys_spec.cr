# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/settings"

describe Facet::Settings::Keys do
  describe ".descriptor?" do
    it "resolves descriptors, unknown keys, and core defaults" do
      d = Facet::Settings::Keys.descriptor?("core", "timezone")
      d.should_not be_nil
      d.not_nil!.kind.should eq(Facet::Settings::Keys::Kind::String)
      d.not_nil!.default.as_s.should eq("auto")

      # returns nil for an unknown key
      Facet::Settings::Keys.descriptor?("core", "nonexistent").should be_nil

      # returns nil for an unknown app
      Facet::Settings::Keys.descriptor?("other_app", "timezone").should be_nil

      # returns the core.show_welcome descriptor with a bool kind and a true default
      d = Facet::Settings::Keys.descriptor?("core", "show_welcome")
      d.should_not be_nil
      d.not_nil!.kind.should eq(Facet::Settings::Keys::Kind::Bool)
      d.not_nil!.default.as_bool.should be_true

      # returns the notifications.in_app descriptor with a bool kind and a true default
      d = Facet::Settings::Keys.descriptor?("notifications", "in_app")
      d.should_not be_nil
      d.not_nil!.kind.should eq(Facet::Settings::Keys::Kind::Bool)
      d.not_nil!.default.as_bool.should be_true

      # returns the notifications.email descriptor with a string kind and a digest default
      d = Facet::Settings::Keys.descriptor?("notifications", "email")
      d.should_not be_nil
      d.not_nil!.kind.should eq(Facet::Settings::Keys::Kind::String)
      d.not_nil!.default.as_s.should eq("digest")
    end
  end

  describe ".for_app" do
    it "lists descriptors per app and returns empty for unknown apps" do
      descriptors = Facet::Settings::Keys.for_app("core")
      keys = descriptors.map(&.key).sort!
      keys.should eq(["language", "pinned_collection_views", "pinned_doctypes", "show_welcome", "timezone"])

      # returns an empty array for an unknown app
      Facet::Settings::Keys.for_app("other_app").should be_empty

      # lists the in_app descriptor for the notifications app
      descriptors = Facet::Settings::Keys.for_app("notifications")
      descriptors.map(&.key).should eq(["in_app", "email"])
    end
  end

  describe ".validate" do
    it "validates timezone, language, notifications, welcome, and pinned lists" do
      error = Facet::Settings::Keys.validate("core", "timezone", JSON::Any.new("UTC"))
      error.should be_nil

      # accepts a real IANA timezone name
      error = Facet::Settings::Keys.validate("core", "timezone", JSON::Any.new("Europe/Paris"))
      error.should be_nil

      # accepts the auto sentinel (follow the browser)
      error = Facet::Settings::Keys.validate("core", "timezone", JSON::Any.new("auto"))
      error.should be_nil

      # rejects an invalid timezone name
      error = Facet::Settings::Keys.validate("core", "timezone", JSON::Any.new("Bogus/Nowhere"))
      error.should_not be_nil
      error.not_nil!.should contain("Invalid timezone")

      # rejects a non-string timezone
      error = Facet::Settings::Keys.validate("core", "timezone", JSON::Any.new(42))
      error.should_not be_nil
      error.not_nil!.should contain("must be a string")

      # accepts the allowed language 'en'
      error = Facet::Settings::Keys.validate("core", "language", JSON::Any.new("en"))
      error.should be_nil

      # accepts the allowed language 'fr'
      error = Facet::Settings::Keys.validate("core", "language", JSON::Any.new("fr"))
      error.should be_nil

      # rejects an unsupported language
      error = Facet::Settings::Keys.validate("core", "language", JSON::Any.new("de"))
      error.should_not be_nil
      error.not_nil!.should contain("Unsupported language")

      # rejects an unregistered key
      error = Facet::Settings::Keys.validate("core", "nonexistent", JSON::Any.new("value"))
      error.should_not be_nil
      error.not_nil!.should contain("Unknown setting")

      # accepts a boolean in_app value
      Facet::Settings::Keys.validate("notifications", "in_app", JSON::Any.new(true)).should be_nil
      Facet::Settings::Keys.validate("notifications", "in_app", JSON::Any.new(false)).should be_nil

      # rejects a non-boolean in_app value
      error = Facet::Settings::Keys.validate("notifications", "in_app", JSON::Any.new("yes"))
      error.should_not be_nil
      error.not_nil!.should contain("must be a boolean")

      # accepts the three notifications.email modes
      %w[digest instant off].each do |mode|
        Facet::Settings::Keys.validate("notifications", "email", JSON::Any.new(mode)).should be_nil
      end

      # rejects an unsupported notifications.email mode
      error = Facet::Settings::Keys.validate("notifications", "email", JSON::Any.new("daily"))
      error.should_not be_nil
      error.not_nil!.should contain("Unsupported email mode")

      # rejects a non-string notifications.email value
      error = Facet::Settings::Keys.validate("notifications", "email", JSON::Any.new(1))
      error.should_not be_nil
      error.not_nil!.should contain("must be a string")

      # accepts boolean show_welcome values
      Facet::Settings::Keys.validate("core", "show_welcome", JSON::Any.new(true)).should be_nil
      Facet::Settings::Keys.validate("core", "show_welcome", JSON::Any.new(false)).should be_nil

      # rejects a non-boolean show_welcome value
      error = Facet::Settings::Keys.validate("core", "show_welcome", JSON::Any.new("yes"))
      error.should_not be_nil
      error.not_nil!.should contain("must be a boolean")

      # rejects an unregistered key in the notifications app
      error = Facet::Settings::Keys.validate("notifications", "digest", JSON::Any.new(true))
      error.should_not be_nil
      error.not_nil!.should contain("Unknown setting")

      # accepts an empty pinned_doctypes array
      error = Facet::Settings::Keys.validate("core", "pinned_doctypes", JSON::Any.new([] of JSON::Any))
      error.should be_nil

      # accepts a list of qualified doctype names
      value = JSON::Any.new([JSON::Any.new("crm.Company"), JSON::Any.new("hr.Employee")])
      error = Facet::Settings::Keys.validate("core", "pinned_doctypes", value)
      error.should be_nil

      # rejects a non-array pinned_doctypes
      error = Facet::Settings::Keys.validate("core", "pinned_doctypes", JSON::Any.new("crm.Company"))
      error.should_not be_nil
      error.not_nil!.should contain("must be an array")

      # rejects a non-string element in pinned_doctypes
      value = JSON::Any.new([JSON::Any.new("crm.Company"), JSON::Any.new(42)])
      error = Facet::Settings::Keys.validate("core", "pinned_doctypes", value)
      error.should_not be_nil
      error.not_nil!.should contain("only contain strings")

      # rejects a malformed doctype name in pinned_doctypes
      value = JSON::Any.new([JSON::Any.new("no-dot-name")])
      error = Facet::Settings::Keys.validate("core", "pinned_doctypes", value)
      error.should_not be_nil
      error.not_nil!.should contain("Invalid doctype name")

      # accepts an empty pinned_collection_views array
      error = Facet::Settings::Keys.validate("core", "pinned_collection_views", JSON::Any.new([] of JSON::Any))
      error.should be_nil

      # accepts a list of view ids
      value = JSON::Any.new([JSON::Any.new("01J0ABC123DEF456"), JSON::Any.new("01J0XYZ789")])
      error = Facet::Settings::Keys.validate("core", "pinned_collection_views", value)
      error.should be_nil

      # rejects a non-array pinned_collection_views
      error = Facet::Settings::Keys.validate("core", "pinned_collection_views", JSON::Any.new("01J0ABC"))
      error.should_not be_nil
      error.not_nil!.should contain("must be an array")

      # rejects a non-string element in pinned_collection_views
      value = JSON::Any.new([JSON::Any.new("01J0ABC"), JSON::Any.new(42)])
      error = Facet::Settings::Keys.validate("core", "pinned_collection_views", value)
      error.should_not be_nil
      error.not_nil!.should contain("only contain strings")

      # rejects an empty string element in pinned_collection_views
      value = JSON::Any.new([JSON::Any.new("")])
      error = Facet::Settings::Keys.validate("core", "pinned_collection_views", value)
      error.should_not be_nil
      error.not_nil!.should contain("must not contain empty strings")
    end
  end
end
