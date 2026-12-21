# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "spec"
require "../../src/templating"
require "../../src/doctype/validation"
require "../../src/document/display_name"

private def template_cache_spec_definition(source : String) : Facet::Doctype::DoctypeDefinition
  raw = %({
    "doctype": "Widget",
    "domain": "test",
    "aggregate_root": false,
    "display_name": #{source.to_json},
    "fields": {"name": {"type": "string"}}
  })
  Facet::Doctype::DoctypeDefinition.from_json(JSON.parse(raw))
end

private def template_cache_spec_bindings : Crinja::Variables
  bindings = Crinja::Variables.new
  bindings["name"] = Crinja::Value.new("Ada")
  bindings
end

class TemplateCacheSpecResolver < Facet::Templating::ReferenceResolver
  def resolve(qualified_target_doctype : String, doc_id : String) : String?
    nil
  end
end

describe "Templating compile-cache bounds" do
  after_each do
    Facet::Templating::Engine.configure
  end

  it "evicts the least recently used source and recompiles on the next miss" do
    Facet::Templating::Engine.configure(max_entries: 2, max_source_bytes: 1024_i64)
    a = "A {{ name }}"
    b = "B {{ name }}"
    c = "C {{ name }}"

    first_a = Facet::Templating::Engine.compile(a)
    first_b = Facet::Templating::Engine.compile(b)
    Facet::Templating::Engine.compile(a).should be(first_a)
    Facet::Templating::Engine.compile(c)

    Facet::Templating::Engine.compile(a).should be(first_a)
    recompiled_b = Facet::Templating::Engine.compile(b)
    recompiled_b.should_not be(first_b)
    Facet::Templating::Engine.render(b, template_cache_spec_bindings).should eq("B Ada")
  end

  it "evicts by source bytes before the entry cap is reached" do
    Facet::Templating::Engine.configure(max_entries: 10, max_source_bytes: 10_i64)
    first_source = "123456"
    second_source = "abcdef"
    first = Facet::Templating::Engine.compile(first_source)
    second = Facet::Templating::Engine.compile(second_source)

    Facet::Templating::Engine.compile(second_source).should be(second)
    Facet::Templating::Engine.compile(first_source).should_not be(first)
  end

  it "does not retain a source over the byte cap" do
    Facet::Templating::Engine.configure(max_entries: 2, max_source_bytes: 4_i64)
    source = "12345"

    first = Facet::Templating::Engine.compile(source)
    second = Facet::Templating::Engine.compile(source)
    second.should_not be(first)
    Facet::Templating::Engine.render(source, Crinja::Variables.new).should eq(source)
  end

  it "keeps failed compiles out of the cache" do
    Facet::Templating::Engine.configure(max_entries: 1, max_source_bytes: 1024_i64)
    source = "{{ name }}"
    compiled = Facet::Templating::Engine.compile(source)

    expect_raises(Facet::Templating::Error, "Invalid template") do
      Facet::Templating::Engine.compile("{{ broken")
    end
    Facet::Templating::Engine.compile(source).should be(compiled)
  end

  it "rejects invalid cache bounds" do
    expect_raises(ArgumentError, "max_entries") do
      Facet::Templating::Engine.configure(max_entries: 0)
    end
    expect_raises(ArgumentError, "max_source_bytes") do
      Facet::Templating::Engine.configure(max_source_bytes: 0_i64)
    end
  end

  it "keeps validation and display-name rendering correct under concurrent access" do
    Facet::Templating::Engine.configure(max_entries: 2, max_source_bytes: 128_i64)
    done = Channel(String).new
    resolver = TemplateCacheSpecResolver.new

    spawn(name: "template-cache-validation") do
      begin
        16.times do |index|
          definition = template_cache_spec_definition("{{ name }}-#{index}")
          errors = Facet::Doctype::Validation.validate(definition, creation: false)
          raise "unexpected validation errors: #{errors}" unless errors.empty?
        end
        done.send("ok")
      rescue ex : Exception
        done.send("validation: #{ex.class}: #{ex.message}")
      end
    end

    spawn(name: "template-cache-render") do
      begin
        16.times do |index|
          definition = template_cache_spec_definition("{{ name }}-#{index}")
          content = JSON.parse(%({"name":"Ada"}))
          rendered = Facet::Document::DisplayName.compute(definition, content, resolver)
          raise "unexpected render: #{rendered}" unless rendered == "Ada-#{index}"
        end
        done.send("ok")
      rescue ex : Exception
        done.send("render: #{ex.class}: #{ex.message}")
      end
    end

    outcomes = [] of String
    2.times { outcomes << done.receive }
    outcomes.should eq(["ok", "ok"])
  end
end
