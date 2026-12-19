// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { getContext, setContext } from 'svelte';
import { englishMessages, type ChatMessages } from './messages.js';

const MESSAGES_KEY = Symbol('facet-chat-messages');

export interface MessagesContext {
	readonly current: ChatMessages;
}

/** Share one mount's catalog with its Svelte children. */
export function provideMessages(resolve: () => ChatMessages): void {
	setContext<MessagesContext>(MESSAGES_KEY, {
		get current() {
			return resolve();
		}
	});
}

/** Read the nearest mount catalog. Direct component mounts keep English. */
export function getMessagesContext(): MessagesContext {
	return getContext<MessagesContext>(MESSAGES_KEY) ?? { current: englishMessages };
}
