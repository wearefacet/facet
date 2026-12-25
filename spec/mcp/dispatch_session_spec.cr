# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/config"
require "../../src/mcp"

private def receive_mcp_session_signal(channel : Channel(Nil), label : String) : Nil
  select
  when channel.receive
    nil
  when timeout(5.seconds)
    raise "Timed out waiting for #{label}"
  end
end

describe "MCP::Dispatch session semaphore eviction" do
  it "evicts idle sessions, tracks active users and waiters, and recovers after exceptions" do
    # removes idle entries after many sequential session ids
    50.times do |i|
      sid = "sequential-#{i}"
      Facet::MCP::Dispatch.with_session_slot(sid) { }
      Facet::MCP::Dispatch.semaphore_counts(sid).should be_nil
    end

    Facet::MCP::Dispatch.semaphore_count.should eq(0)
    # keeps an entry while users and waiters are active
    cap = Facet::Config.instance.mcp.max_concurrency_per_sid
    sid = "active-waiters-#{Random::Secure.hex(8)}"
    entered = Channel(Nil).new(cap)
    release = Channel(Nil).new(cap)
    done = Channel(Nil).new(cap + 1)

    cap.times do
      spawn(name: "mcp-session-active") do
        Facet::MCP::Dispatch.with_session_slot(sid) do
          entered.send(nil)
          release.receive
        end
        done.send(nil)
      end
    end
    cap.times { receive_mcp_session_signal(entered, "active users") }
    Facet::MCP::Dispatch.semaphore_counts(sid).should eq({cap, 0})

    waiter_entered = Channel(Nil).new(1)
    waiter_release = Channel(Nil).new(1)
    spawn(name: "mcp-session-waiter") do
      Facet::MCP::Dispatch.with_session_slot(sid) do
        waiter_entered.send(nil)
        waiter_release.receive
      end
      done.send(nil)
    end

    assert_eventually(timeout: 5.0, interval: 0.001) do
      Facet::MCP::Dispatch.semaphore_counts(sid) == {cap + 1, 1}
    end
    Facet::MCP::Dispatch.semaphore_counts(sid).should eq({cap + 1, 1})

    release.send(nil)
    receive_mcp_session_signal(waiter_entered, "the waiter")
    assert_eventually(timeout: 5.0, interval: 0.001) do
      Facet::MCP::Dispatch.semaphore_counts(sid) == {cap, 0}
    end
    Facet::MCP::Dispatch.semaphore_counts(sid).should eq({cap, 0})

    (cap - 1).times { release.send(nil) }
    waiter_release.send(nil)
    (cap + 1).times { receive_mcp_session_signal(done, "session users") }
    Facet::MCP::Dispatch.semaphore_counts(sid).should be_nil
    # releases every slot after an exception
    cap = Facet::Config.instance.mcp.max_concurrency_per_sid
    sid = "exception-#{Random::Secure.hex(8)}"

    expect_raises(Exception, "boom") do
      Facet::MCP::Dispatch.with_session_slot(sid) { raise "boom" }
    end
    Facet::MCP::Dispatch.semaphore_counts(sid).should be_nil

    entered = Channel(Nil).new(cap)
    release = Channel(Nil).new(cap)
    done = Channel(Nil).new(cap)
    cap.times do
      spawn(name: "mcp-session-after-error") do
        Facet::MCP::Dispatch.with_session_slot(sid) do
          entered.send(nil)
          release.receive
        end
        done.send(nil)
      end
    end

    cap.times { receive_mcp_session_signal(entered, "slots after an exception") }
    cap.times { release.send(nil) }
    cap.times { receive_mcp_session_signal(done, "users after an exception") }
    Facet::MCP::Dispatch.semaphore_counts(sid).should be_nil
    # creates a fresh usable semaphore after eviction
    cap = Facet::Config.instance.mcp.max_concurrency_per_sid
    sid = "reuse-#{Random::Secure.hex(8)}"
    Facet::MCP::Dispatch.with_session_slot(sid) { }
    Facet::MCP::Dispatch.semaphore_counts(sid).should be_nil

    entered = Channel(Nil).new(cap)
    release = Channel(Nil).new(cap)
    done = Channel(Nil).new(cap)
    cap.times do
      spawn(name: "mcp-session-reuse") do
        Facet::MCP::Dispatch.with_session_slot(sid) do
          entered.send(nil)
          release.receive
        end
        done.send(nil)
      end
    end

    cap.times { receive_mcp_session_signal(entered, "fresh semaphore slots") }
    Facet::MCP::Dispatch.semaphore_counts(sid).should eq({cap, 0})
    cap.times { release.send(nil) }
    cap.times { receive_mcp_session_signal(done, "reused session users") }
    Facet::MCP::Dispatch.semaphore_counts(sid).should be_nil
    # keeps counts and slots correct during concurrent cycles
    cap = Facet::Config.instance.mcp.max_concurrency_per_sid
    sid = "cycles-#{Random::Secure.hex(8)}"
    workers = 8
    iterations = 40
    mutex = Mutex.new
    active = 0
    max_active = 0
    failures = 0
    done = Channel(Nil).new(workers)

    workers.times do
      spawn(name: "mcp-session-cycle") do
        begin
          iterations.times do
            Facet::MCP::Dispatch.with_session_slot(sid) do
              mutex.synchronize do
                active += 1
                max_active = active if active > max_active
                failures += 1 if active > cap
              end

              if counts = Facet::MCP::Dispatch.semaphore_counts(sid)
                mutex.synchronize do
                  failures += 1 if counts[0] < 1 || counts[1] < 0
                end
              else
                mutex.synchronize { failures += 1 }
              end

              Fiber.yield
              mutex.synchronize { active -= 1 }
            end
          end
        rescue
          mutex.synchronize { failures += 1 }
        ensure
          done.send(nil)
        end
      end
    end

    workers.times { receive_mcp_session_signal(done, "concurrent cycles") }
    mutex.synchronize do
      active.should eq(0)
      max_active.should be <= cap
      failures.should eq(0)
    end
    Facet::MCP::Dispatch.semaphore_counts(sid).should be_nil
  end
end
