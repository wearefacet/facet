# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "redis"
require "../config"

module Facet
  # Shared Redis client factory for the feature modules.
  #
  # The `event.url` config key is the single source of truth for the Redis
  # endpoint — every module that talks to Redis builds its client here.
  # Per-call users must use `with_client`. A subscriber or another long-lived
  # owner must keep the client and close it explicitly. No pooling, no state.
  module Redis
    # A fresh client bound to the configured `event.url`.
    def self.client : ::Redis::Client
      ::Redis::Client.new(URI.parse(Config.instance.event.url))
    end

    # A fresh client for an explicitly injected URL — used by callers that
    # receive the URL as a parameter (the hooks scheduler and the assistant
    # stream-cancel bus) so tests can isolate their own Redis instance.
    def self.client(url : String) : ::Redis::Client
      ::Redis::Client.new(URI.parse(url))
    end

    # Yields a fresh client and closes it on return or exception.
    def self.with_client(& : ::Redis::Client -> T) : T forall T
      client = self.client
      begin
        yield client
      ensure
        client.close
      end
    end

    # Yields a fresh client for an explicit URL and closes it on return or
    # exception.
    def self.with_client(url : String, & : ::Redis::Client -> T) : T forall T
      client = self.client(url)
      begin
        yield client
      ensure
        client.close
      end
    end
  end
end
