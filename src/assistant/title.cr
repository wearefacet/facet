# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

module Facet
  module Assistant
    # Derives the auto-title of a conversation from its first user message.
    #
    # The stream route calls `.title_from_content` after the first turn
    # opens; `Conversation.set_title` stores the value in the conversation's
    # `context` jsonb. The rule is deliberately mechanical — no model call:
    # drop the injected `[Page context: …]` prefix the chat window prepends
    # to every message (it is prompt scaffolding, never a user-facing title),
    # collapse all whitespace runs (newlines included) into single spaces,
    # trim, and cap at 60 characters with an ellipsis. A blank or absent
    # content yields `nil` and the caller skips the write.
    module Title
      # Maximum stored title length, ellipsis included.
      MAX_LENGTH = 60

      # The page-context prefix the chat window prepends, e.g.
      # `[Page context: Viewing: Northwind (draft) · check]`. Anchored at the
      # start; the closing bracket ends the block.
      PAGE_CONTEXT_PREFIX = /\A\s*\[Page context:[^\]]*\]\s*/i

      # Derives the title, or `nil` when the message carries no usable text.
      def self.from_content(content : String?) : String?
        stripped = content.try(&.sub(PAGE_CONTEXT_PREFIX, ""))
        value = stripped.try(&.gsub(/\s+/, " "))
        return nil if value.nil?
        value = value.strip
        return nil if value.empty?
        return value[0, MAX_LENGTH - 1] + "…" if value.size > MAX_LENGTH
        value
      end
    end
  end
end
