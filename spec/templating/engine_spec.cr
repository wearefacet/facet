# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/templating"

describe Facet::Templating::Engine do
  describe ".render" do
    # Regression: Crinja 0.9.0's `config.autoescape = Bool` setter is
    # inverted, so the engine must assign `Autoescape::DISABLED` directly.
    # With autoescape on, every string printed from a template goes through
    # `HTML.escape` and stored labels carry entities (`'` → `&#39;`).
    it "renders substitution and autoescape cases" do
      # renders a simple substitution
      bindings = Crinja::Variables.new
      bindings["name"] = Crinja::Value.new("Ada")
      Facet::Templating::Engine.render("Hello {{ name }}", bindings).should eq("Hello Ada")

      # renders HTML-special characters verbatim (autoescape off)
      bindings = Crinja::Variables.new
      bindings["label"] = Crinja::Value.new(%(Meuleuse d'angle & "tronçonnage" <A>))
      Facet::Templating::Engine.render("{{ label }}", bindings)
        .should eq(%(Meuleuse d'angle & "tronçonnage" <A>))
    end

    it "wraps compile and runtime errors" do
      # raises Templating::Error on invalid syntax
      expect_raises(Facet::Templating::Error, "Invalid template") do
        Facet::Templating::Engine.compile("{{ unclosed")
      end

      # raises Templating::Error on a runtime failure
      bindings = Crinja::Variables.new
      bindings["n"] = Crinja::Value.new(5)
      expect_raises(Facet::Templating::Error) do
        Facet::Templating::Engine.render("{{ n.foo() }}", bindings)
      end
    end

    it "caches compiled templates" do
      Facet::Templating::Engine.compile("{{ a }}").should be(
        Facet::Templating::Engine.compile("{{ a }}")
      )
    end
  end

  describe ".roots" do
    it "collects roots from output expressions and names" do
      # collects root variables from output expressions
      Facet::Templating::Engine.roots("{{ a }} {{ b.c }} {{ d['e'] }}").should eq(["a", "b", "d"])

      # collects a root once
      Facet::Templating::Engine.roots("{{ a }} {{ a | upper }}").should eq(["a"])

      # excludes filter, test, and function names
      Facet::Templating::Engine.roots("{{ a | upper }} {{ range(3) }}").should eq(["a"])
    end

    it "collects roots from tag bodies and assignments" do
      # collects roots from tag bodies and tag arguments
      Facet::Templating::Engine.roots("{% if flag %}{{ name }}{% endif %}").should eq(["flag", "name"])

      # collects roots from tag conditions and assignments without treating locals as fields
      Facet::Templating::Engine.roots("{% if flag %}{{ name }}{% endif %}{% set alias = salary %}{{ alias }}")
        .should eq(["flag", "name", "salary"])
    end

    it "excludes locals and checks block scope" do
      # excludes loop, set, and with locals from roots
      Facet::Templating::Engine.roots("{% for item in items if item.active %}{{ item.name }}{{ loop.index }}{% endfor %}")
        .should eq(["items"])
      Facet::Templating::Engine.roots("{% set label = salary %}{{ label }}").should eq(["salary"])
      Facet::Templating::Engine.roots("{% set block %}literal{% endset %}{{ block }}").should eq([] of String)
      Facet::Templating::Engine.roots("{% with x = salary %}{{ x }}{% endwith %}").should eq(["salary"])

      # does not leak loop and with locals outside their block
      Facet::Templating::Engine.roots("{% for item in items %}{% endfor %}{{ item }}")
        .should eq(["item", "items"])
      Facet::Templating::Engine.roots("{% with x = salary %}{% endwith %}{{ x }}")
        .should eq(["salary", "x"])

      # does not treat a conditional set as a local outside its branch
      Facet::Templating::Engine.roots("{% if false %}{% set salary = '' %}{% endif %}{{ salary }}")
        .should eq(["salary"])
      Facet::Templating::Engine.roots("{% if flag %}{% set x = 'a' %}{% endif %}{{ x }}")
        .should eq(["flag", "x"])
    end

    it "checks branch assignments and static text" do
      # merges a set local only when every branch assigns it
      Facet::Templating::Engine.roots("{% if flag %}{% set x = 'a' %}{% else %}{% set x = 'b' %}{% endif %}{{ x }}")
        .should eq(["flag"])
      Facet::Templating::Engine.roots("{% if flag %}{% set x = 'a' %}{% else %}{{ x }}{% endif %}")
        .should eq(["flag", "x"])

      # does not expose an if-branch assignment to an elif condition
      Facet::Templating::Engine.roots("{% if flag %}{% set salary = '' %}{% elif salary %}{% endif %}")
        .should eq(["flag", "salary"])

      # does not expose a for-else assignment outside the else branch
      Facet::Templating::Engine.roots("{% for x in [1] %}{% else %}{% set salary = '' %}{% endfor %}{{ salary }}")
        .should eq(["salary"])

      # returns an empty list for a static template
      Facet::Templating::Engine.roots("plain text").should be_empty
    end

    it "raises on a tag whose dependencies cannot be checked" do
      expect_raises(Facet::Templating::Error, "Cannot check") do
        Facet::Templating::Engine.roots("{% include 'other' %}")
      end
    end
  end

  describe ".paths" do
    it "collects paths from expressions and conditions" do
      # collects dotted and string-indexed variable paths
      Facet::Templating::Engine.paths("{{ a }} {{ b.c }} {{ content['salary'] }}")
        .should eq([["a"], ["b", "c"], ["content", "salary"]])

      # collects paths from tag bodies, conditions, and filter arguments
      Facet::Templating::Engine.paths("{% if flag %}{{ name | default(alias) }}{% endif %}")
        .should eq([["alias"], ["flag"], ["name"]])

      # collects paths from tag conditions
      Facet::Templating::Engine.paths("{% if salary > 100000 %}high{% else %}low{% endif %}")
        .should eq([["salary"]])
    end

    it "collects paths from assignments and local blocks" do
      # collects paths from assignments without treating targets as fields
      Facet::Templating::Engine.paths("{% set hidden = salary %}{{ hidden }}")
        .should eq([["salary"]])
      Facet::Templating::Engine.paths("{% set first = salary, second = first %}{{ second }}")
        .should eq([["salary"]])

      # collects paths from for, with, and filter tags without treating locals as fields
      Facet::Templating::Engine.paths("{% for item in items %}{{ item }}{% endfor %}")
        .should eq([["items"]])
      Facet::Templating::Engine.paths("{% for item in items if item.active %}{{ item.name }}{% endfor %}")
        .should eq([["items"]])
      Facet::Templating::Engine.paths("{% for item in items %}{{ loop.index }}{% endfor %}")
        .should eq([["items"]])
      Facet::Templating::Engine.paths("{% with x = salary %}{{ x }}{% endwith %}")
        .should eq([["salary"]])
      Facet::Templating::Engine.paths("{% filter replace(a, b) %}{{ name }}{% endfilter %}")
        .should eq([["a"], ["b"], ["name"]])

      # collects dependencies inside loop and with argument expressions
      Facet::Templating::Engine.paths("{% for item in items if item.flag and threshold > 0 %}{{ item.name }}{% endfor %}")
        .should eq([["items"], ["threshold"]])
      Facet::Templating::Engine.paths("{% with x = salary.bonus %}{{ x }}{% endwith %}")
        .should eq([["salary", "bonus"]])
    end

    it "keeps conditional and for-else locals in scope" do
      # keeps a conditional set local to its branch
      Facet::Templating::Engine.paths("{% if false %}{% set salary = '' %}{% endif %}{{ salary }}")
        .should eq([["salary"]])
      Facet::Templating::Engine.paths("{% if flag %}{% set x = 'a' %}{% endif %}{{ x }}")
        .should eq([["flag"], ["x"]])
      Facet::Templating::Engine.paths("{% if flag %}{% set x = 'a' %}{% else %}{% set x = 'b' %}{% endif %}{{ x }}")
        .should eq([["flag"]])

      # does not expose a for-else assignment outside the else branch
      Facet::Templating::Engine.paths("{% for x in [1] %}{% else %}{% set salary = '' %}{% endfor %}{{ salary }}")
        .should eq([["salary"]])
    end

    it "ignores raw bodies and non-field names" do
      # ignores block-set targets and raw bodies
      Facet::Templating::Engine.paths("{% set block %}literal{% endset %}").should be_empty
      Facet::Templating::Engine.paths("{% set block %}literal{% endset %}{{ block }}").should be_empty
      Facet::Templating::Engine.paths("{% raw %}{{ salary }}{% endraw %}").should be_empty

      # excludes function and filter names
      Facet::Templating::Engine.paths("{{ range(3) }} {{ a | upper }}")
        .should eq([["a"]])
    end

    it "raises on a tag whose dependencies cannot be checked" do
      expect_raises(Facet::Templating::Error, "Cannot check") do
        Facet::Templating::Engine.paths("{% include 'other' %}")
      end
    end
  end
end

describe Facet::Templating::Context do
  it "binds every declared field, blank for missing ones" do
    defn = build_templating_defn({
      "present" => templating_field("string"),
      "absent"  => templating_field("string"),
    })
    bindings = Facet::Templating::Context.build(defn, JSON.parse(%({"present": "x"})))
    bindings.has_key?("present").should be_true
    bindings.has_key?("absent").should be_true
    bindings.has_key?("content").should be_true
  end

  it "renders blank nodes as empty and keeps nested paths safe" do
    defn = build_templating_defn({"a" => templating_field("object"), "b" => templating_field("object")})
    bindings = Facet::Templating::Context.build(defn, JSON.parse(%({"a": {"x": 1}})))
    Facet::Templating::Engine.render("[{{ a.x }}][{{ b.y.z }}]", bindings).should eq("[1][]")
  end

  it "formats money objects by shape" do
    defn = build_templating_defn({"obj" => templating_field("object")})
    bindings = Facet::Templating::Context.build(
      defn,
      JSON.parse(%({"obj": {"price": {"value": "10", "currency": "USD"}}})),
    )
    Facet::Templating::Engine.render("{{ obj.price }}", bindings).should eq("USD 10")
  end

  it "resolves reference fields through the resolver" do
    defn = build_templating_defn({"company_id" => JSON.parse(%({"type": "reference", "doctype": "crm.Company"}))})
    resolver = TemplatingStubResolver.new({} of {String, String} => String?)
    bindings = Facet::Templating::Context.build(defn, JSON.parse(%({})), resolver)
    Facet::Templating::Engine.render("{{ company_id }}", bindings).should eq("Company")
  end

  it "binds the reserved display_name variable with and without a caller value" do
    # binds the reserved display_name variable when the caller supplies it
    defn = build_templating_defn({"name" => templating_field("string")})
    bindings = Facet::Templating::Context.build(defn, JSON.parse(%({"name": "x"})), nil, "Ada Lovelace")
    Facet::Templating::Engine.render("{{ display_name }}", bindings).should eq("Ada Lovelace")

    # binds a blank display_name when the caller supplies none
    defn = build_templating_defn({"name" => templating_field("string")})
    bindings = Facet::Templating::Context.build(defn, JSON.parse(%({"name": "x"})))
    Facet::Templating::Engine.render("[{{ display_name }}]", bindings).should eq("[]")
  end

  it "lets the reserved display_name variable win over a same-named field" do
    defn = build_templating_defn({"display_name" => templating_field("string")})
    content = JSON.parse(%({"display_name": "from field"}))

    supplied = Facet::Templating::Context.build(defn, content, nil, "from caller")
    Facet::Templating::Engine.render("{{ display_name }}", supplied).should eq("from caller")

    # Even a nil value overrides the field binding — reserved variables
    # bind after the field loop, the same precedence `content` has.
    unsupplied = Facet::Templating::Context.build(defn, content)
    Facet::Templating::Engine.render("[{{ display_name }}]", unsupplied).should eq("[]")
  end
end

class TemplatingStubResolver < Facet::Templating::ReferenceResolver
  @lookup : Hash({String, String}, String?)

  def initialize(lookup : Hash({String, String}, String?))
    @lookup = lookup
  end

  def resolve(qualified_target_doctype : String, doc_id : String) : String?
    @lookup[{qualified_target_doctype, doc_id}]?
  end
end

def templating_field(type : String)
  JSON.parse(%({"type": "#{type}"}))
end

def build_templating_defn(fields : Hash(String, JSON::Any), domain = "test")
  raw = {
    "doctype" => "Widget",
    "domain"  => domain,
    "fields"  => fields,
  }
  Facet::Doctype::DoctypeDefinition.from_json(JSON.parse(raw.to_json))
end
