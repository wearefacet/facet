# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "../../src/http/server"
require "../support/http_helper"
require "../support/http_helpers"

HTTPTest.init

# Seeds the `identity.Person` doctype used by the request-limit examples.
private def seed_request_limits_doctype : Nil
  with_db do |db|
    ensure_domain(db, "identity")
    defn = load_doctype_schema("identity.Person/definition.yml")
    create_doctype(defn)
  end
end

# Calls the API with a JSON request body and returns the response.
private def request_limits_call(http_method : String, path : String, body : String) : HTTP::Client::Response
  request = HTTP::Request.new(http_method, path,
    headers: HTTP::Headers{"Content-Type" => "application/json"},
    body: body)
  call_api(request)
end

# Creates one Person through the HTTP create route and returns its id.
private def request_limits_person(full_name : String, email : String) : String
  create_doc_id_http("identity", "Person",
    %({"full_name": "#{full_name}", "email": "#{email}", "date_of_birth": "1990-01-01"}))
end

describe "HTTP request resource limits", tags: "db" do
  before_each { seed_request_limits_doctype }

  it "accepts a normal create and list request" do
    resp = request_limits_call("POST", "/Api/identity/Person",
      %({"full_name": "Limits Normal", "email": "limits-normal@test.com", "date_of_birth": "1990-01-01"}))
    assert_http_status(resp, 201)

    listed = list_documents_http("identity", "Person")
    assert_http_status(listed, 200)
    parse_body(listed)["data"].as_a.size.should eq(1)
  end

  it "rejects an oversized JSON document body with 413" do
    oversized = %({"full_name": "#{"a" * (Facet::HTTP::BodyLimit::DEFAULT_JSON_BYTES + 1)}"})
    resp = request_limits_call("POST", "/Api/identity/Person", oversized)
    assert_http_status(resp, 413)
    parse_body(resp)["error"].as_s.should contain("maximum allowed size")
  end

  it "rejects an oversized GET list body with 413" do
    oversized = %({"pad": "#{"a" * (Facet::HTTP::BodyLimit::LIST_JSON_BYTES + 1)}"})
    resp = request_limits_call("GET", "/Api/identity/Person", oversized)
    assert_http_status(resp, 413)
    parse_body(resp)["error"].as_s.should contain("maximum allowed size")
  end

  it "rejects an oversized QUERY list body with 413" do
    oversized = %({"pad": "#{"a" * (Facet::HTTP::BodyLimit::LIST_JSON_BYTES + 1)}"})
    resp = request_limits_call("QUERY", "/Api/identity/Person", oversized)
    assert_http_status(resp, 413)
    parse_body(resp)["error"].as_s.should contain("maximum allowed size")
  end

  it "rejects a GET list page whose offset overflows Int32 with 422" do
    request_limits_person("Limits Overflow", "limits-overflow@test.com")
    resp = list_documents_http("identity", "Person", "page=2147483647&items=1000")
    assert_http_status(resp, 422)
    parse_body(resp)["error"].as_s.should contain("Invalid pagination")
  end

  it "rejects a QUERY list page whose offset overflows Int32 with 422" do
    resp = request_limits_call("QUERY", "/Api/identity/Person",
      %({"page": 2147483647, "items": 1000}))
    assert_http_status(resp, 422)
    parse_body(resp)["error"].as_s.should contain("Invalid pagination")
  end

  it "accepts a normal page 2 request" do
    request_limits_person("Limits Page One", "limits-page-1@test.com")
    request_limits_person("Limits Page Two", "limits-page-2@test.com")

    resp = list_documents_http("identity", "Person", "page=2&items=1")
    assert_http_status(resp, 200)
    parse_body(resp)["data"].as_a.size.should eq(1)
  end

  it "rejects a filter map above the filter cap with 422" do
    filters = {} of String => String
    (Facet::Util::FilterSet::MAX_FILTERS + 1).times do |i|
      filters["ghost_#{i}__eq"] = "v"
    end

    resp = request_limits_call("QUERY", "/Api/identity/Person", {filters: filters}.to_json)
    assert_http_status(resp, 422)
    parse_body(resp)["error"].as_s.should contain("Too many filters")
  end
end
