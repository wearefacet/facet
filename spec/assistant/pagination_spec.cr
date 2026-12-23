# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "../../src/http/server"
require "../../src/assistant"
require "../support/http_helper"

HTTPTest.init

private def mb17_create_conversation : String
  with_db do |db|
    Facet::Assistant::Conversation.create(
      db, "sess-mb17-#{unique_suffix}", "cache-mb17-#{unique_suffix}", nil
    ).as(Facet::Assistant::Conversation::Result::Created).record.id
  end
end

private def mb17_create_turns(conversation_id : String, count : Int32) : Nil
  with_db do |db|
    count.times do |i|
      Facet::Assistant::Turn.create(
        db,
        conversation_id,
        %([{"role":"user","content":"question-#{i}"}]),
        %([{"role":"assistant","content":"answer-#{i}"}]),
        %({"prompt_tokens":1,"completion_tokens":1,"total_tokens":2}),
        finish_reason: "stop",
      )
    end
  end
end

private def mb17_get_turns(path : String) : HTTP::Client::Response
  call_api(HTTP::Request.new("GET", path))
end

describe "Assistant bounded turn pages", tags: "db" do
  it "walks stable keyset pages and rejects invalid pagination" do
    conversation_id = mb17_create_conversation
    mb17_create_turns(conversation_id, 5)

    first = mb17_get_turns("/Api/assistant/conversations/#{conversation_id}/turns?limit=2")
    assert_http_status(first, 200)
    first_body = JSON.parse(first.body)
    first_body["data"].as_a.map(&.["idx"].as_i).should eq([1, 2])
    first_body["meta"]["more"].as_bool.should be_true
    cursor = first_body["meta"]["next_cursor"].as_s

    second = mb17_get_turns("/Api/assistant/conversations/#{conversation_id}/turns?limit=2&cursor=#{cursor}")
    assert_http_status(second, 200)
    second_body = JSON.parse(second.body)
    second_body["data"].as_a.map(&.["idx"].as_i).should eq([3, 4])
    second_body["meta"]["more"].as_bool.should be_true
    cursor = second_body["meta"]["next_cursor"].as_s

    third = mb17_get_turns("/Api/assistant/conversations/#{conversation_id}/turns?limit=2&cursor=#{cursor}")
    assert_http_status(third, 200)
    third_body = JSON.parse(third.body)
    third_body["data"].as_a.map(&.["idx"].as_i).should eq([5])
    third_body["meta"]["more"].as_bool.should be_false
    third_body["meta"]["next_cursor"].raw.should be_nil

    latest = mb17_get_turns("/Api/assistant/conversations/#{conversation_id}/turns/latest")
    assert_http_status(latest, 200)
    JSON.parse(latest.body)["data"]["idx"].as_i.should eq(5)

    invalid = mb17_get_turns("/Api/assistant/conversations/#{conversation_id}/turns?cursor=not-a-cursor")
    assert_http_status(invalid, 422)
    invalid_limit = mb17_get_turns("/Api/assistant/conversations/#{conversation_id}/turns?limit=0")
    assert_http_status(invalid_limit, 422)
  end

  it "limits running-id reads to the supplied page ids" do
    with_db do |db|
      busy = Facet::Assistant::Conversation.create(
        db, "sess-mb33-busy-#{unique_suffix}", "cache-mb33-busy-#{unique_suffix}", nil
      ).as(Facet::Assistant::Conversation::Result::Created).record
      other = Facet::Assistant::Conversation.create(
        db, "sess-mb33-other-#{unique_suffix}", "cache-mb33-other-#{unique_suffix}", nil
      ).as(Facet::Assistant::Conversation::Result::Created).record
      Facet::Assistant::Turn.open(db, busy.id, %([]), "mb33-busy")
      Facet::Assistant::Turn.open(db, other.id, %([]), "mb33-other")

      ids = Facet::Assistant::Turn.running_conversation_ids(db, [busy.id])
      ids.should contain(busy.id)
      ids.should_not contain(other.id)
      Facet::Assistant::Turn.running_conversation_ids(db, [] of String).should be_empty
      Facet::Assistant::Turn.running_conversation_ids(db, [other.id]).should eq(Set{other.id})
    end
  end
end
