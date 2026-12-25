# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../../spec_helper"
require "../../../src/assistant/app/system_prompt"

PINNED_DAY = Time.utc(2026, 3, 15, 10, 30, 0)

describe Facet::Assistant::App::SystemPrompt do
  it "embeds the static body and builds a stable prompt across calls and conversations" do
    # embeds the static body: identity, etiquette, delete discipline
    prompt = Facet::Assistant::App::SystemPrompt.build("Appas", "editor", today: PINNED_DAY)

    prompt.should contain("Facet app")
    # get_schema-first etiquette
    prompt.should contain("get_schema")
    # RBAC honesty — a denial is final
    prompt.should contain("denial as final")
    # delete discipline
    prompt.should contain("delete_document")

    # builds a byte-identical prompt for repeated calls (stable KV prefix)
    a = Facet::Assistant::App::SystemPrompt.build("Appas", "editor", today: PINNED_DAY)
    b = Facet::Assistant::App::SystemPrompt.build("Appas", "editor", today: PINNED_DAY)
    a.should eq(b)

    # keeps the static prefix byte-identical across conversations
    # The static body is the same for every app conversation — only the
    # Session context block varies. Pin the compile-time TEMPLATE equality.
    a = Facet::Assistant::App::SystemPrompt.build("One", "editor", today: PINNED_DAY)
    b = Facet::Assistant::App::SystemPrompt.build("Two", "viewer", today: PINNED_DAY)
    a.split(Facet::Assistant::App::SystemPrompt::SESSION_HEADER).first
      .should eq(b.split(Facet::Assistant::App::SystemPrompt::SESSION_HEADER).first)

    # builds a byte-identical prompt for repeated calls with the same blocks
    a = Facet::Assistant::App::SystemPrompt.build(
      "Appas", "editor", app_instructions: "Rules.", custom_instructions: "## Custom instructions\n\nBe terse.", language: "fr", today: PINNED_DAY)
    b = Facet::Assistant::App::SystemPrompt.build(
      "Appas", "editor", app_instructions: "Rules.", custom_instructions: "## Custom instructions\n\nBe terse.", language: "fr", today: PINNED_DAY)
    a.should eq(b)
  end

  it "appends the Session context, boundary line, language, app and custom blocks in order" do
    # appends the Session context with the app name, role, and date
    prompt = Facet::Assistant::App::SystemPrompt.build("Appas Portal", "editor", today: PINNED_DAY)

    prompt.should contain("## Session context")
    prompt.should contain("- App: Appas Portal.")
    prompt.should contain("- Active role: editor.")
    prompt.should contain("- Today's date: 2026-03-15 (UTC).")

    static_last_line = Facet::Assistant::App::SystemPrompt::TEMPLATE.rstrip.lines.last
    session_idx = prompt.index("## Session context")
    static_idx = prompt.index(static_last_line)
    session_idx.should be_a(Int32)
    static_idx.should be_a(Int32)
    session_idx.not_nil!.should be > static_idx.not_nil!

    # carries the boundary line in the Session context
    prompt = Facet::Assistant::App::SystemPrompt.build("Appas", "editor", today: PINNED_DAY)
    prompt.should contain("strictly within this app's permissions")

    # appends the language directive after the Session context
    prompt = Facet::Assistant::App::SystemPrompt.build("Appas", "editor", language: "fr", today: PINNED_DAY)

    prompt.should contain("## Language")
    prompt.should contain("`fr`")

    session_idx = prompt.index("## Session context")
    language_idx = prompt.index("## Language")
    language_idx.not_nil!.should be > session_idx.not_nil!

    # appends the app instructions block after the language directive
    prompt = Facet::Assistant::App::SystemPrompt.build(
      "Appas", "editor", app_instructions: "Always quote the ticket number.", language: "fr", today: PINNED_DAY)

    prompt.should contain("## App instructions")
    prompt.should contain("Always quote the ticket number.")

    language_idx = prompt.index("## Language")
    app_idx = prompt.index("## App instructions")
    app_idx.not_nil!.should be > language_idx.not_nil!

    # keeps the custom instructions block at the very end
    custom = "## Custom instructions\n\nBe terse."
    prompt = Facet::Assistant::App::SystemPrompt.build(
      "Appas", "editor", app_instructions: "App rules.", custom_instructions: custom, today: PINNED_DAY)

    app_idx = prompt.index("## App instructions")
    custom_idx = prompt.index("## Custom instructions")
    custom_idx.not_nil!.should be > app_idx.not_nil!

    prompt.rstrip.should end_with(custom)
  end

  it "appends nothing for absent, empty or blank optional blocks" do
    # appends nothing when the app instructions are absent, empty, or blank
    base = Facet::Assistant::App::SystemPrompt.build("Appas", "editor", today: PINNED_DAY)
    Facet::Assistant::App::SystemPrompt.build("Appas", "editor", app_instructions: nil, today: PINNED_DAY).should eq(base)
    Facet::Assistant::App::SystemPrompt.build("Appas", "editor", app_instructions: "", today: PINNED_DAY).should eq(base)
    Facet::Assistant::App::SystemPrompt.build("Appas", "editor", app_instructions: "   \n\t ", today: PINNED_DAY).should eq(base)

    # appends nothing when the custom instructions are absent or empty
    base = Facet::Assistant::App::SystemPrompt.build("Appas", "editor", today: PINNED_DAY)
    Facet::Assistant::App::SystemPrompt.build("Appas", "editor", custom_instructions: nil, today: PINNED_DAY).should eq(base)
    Facet::Assistant::App::SystemPrompt.build("Appas", "editor", custom_instructions: "", today: PINNED_DAY).should eq(base)

    # returns the base prompt when no language is given
    base = Facet::Assistant::App::SystemPrompt.build("Appas", "editor", today: PINNED_DAY)
    Facet::Assistant::App::SystemPrompt.build("Appas", "editor", language: nil, today: PINNED_DAY).should eq(base)
    Facet::Assistant::App::SystemPrompt.build("Appas", "editor", language: "", today: PINNED_DAY).should eq(base)
    Facet::Assistant::App::SystemPrompt.build("Appas", "editor", language: "not a tag", today: PINNED_DAY).should eq(base)
  end
end
