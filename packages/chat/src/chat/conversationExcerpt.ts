// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import type { ChatMessages } from '../messages.js';
import type { Conversation } from '../driver/types.js';

/**
 * The one-line label a conversation row shows, shared by every surface
 * that lists conversations (the rail, the welcome page): the title wins —
 * the auto-title (first user message) or a user rename; the kind label is
 * the fallback — a title-less conversation keeps its surface label
 * ("app conversation", …); the bare fallback is last.
 *
 * The catalog is passed in because this is a pure module — it cannot read
 * the per-mount message context.
 */
export function conversationExcerpt(conv: Conversation, m: ChatMessages): string {
	const title = typeof conv.title === 'string' ? conv.title.trim() : '';
	if (title) return title;
	const kind = typeof conv.context?.kind === 'string' ? conv.context.kind : '';
	if (kind) return m.assistant_conversation_excerpt({ kind });
	return m.assistant_conversation_fallback();
}
