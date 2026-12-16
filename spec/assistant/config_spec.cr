# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
# `agent-cr` and the assistant config travel together — `to_agent_config`
# returns an `Agent::Config`.
require "../../src/assistant"

module Facet
  module Assistant
    describe Config do
      describe "#to_agent_config" do
        # The provider request asks for `stream_options.include_usage` by
        # default; the `assistant.include_usage` file key carries the
        # operator's off switch for a provider that rejects the field.
        it "maps include_usage through to the agent config" do
          Config.new.to_agent_config.include_usage?.should be_true
          Config.new(include_usage: false).to_agent_config.include_usage?.should be_false
        end
      end
    end
  end
end
