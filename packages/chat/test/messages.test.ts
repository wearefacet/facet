// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, expect, it } from 'vitest';
import { createChatMessages, englishMessages, frenchMessages } from '../src/index.js';
import { relativeTime } from '../src/chat/relativeTime.js';

describe('chat message catalogs', () => {
	it('keeps English as the default', () => {
		const messages = createChatMessages();
		expect(messages.assistant_access_denied_title()).toBe('Assistant unavailable');
		expect(messages.assistant_input_placeholder()).toBe('Type a message…');
	});

	it('ships a complete built-in French catalog', () => {
		expect(Object.keys(frenchMessages).sort()).toEqual(Object.keys(englishMessages).sort());
		const messages = createChatMessages(undefined, 'fr');
		expect(messages.assistant_access_denied_title()).toBe('Assistant indisponible');
		expect(messages.assistant_access_denied_body()).toBe(
			"L'assistant n'est pas activé pour cette app, ou votre rôle n'inclut pas l'accès à l'assistant."
		);
		expect(messages.assistant_input_placeholder()).toBe('Saisissez un message…');
	});

	it('applies overrides and keeps English for missing keys', () => {
		const messages = createChatMessages({
			assistant_access_denied_title: () => 'Assistant indisponible',
			assistant_usage_meter: ({ percent, days }) =>
				`${percent} % du budget de ${days} jours utilisé`
		});

		expect(messages.assistant_access_denied_title()).toBe('Assistant indisponible');
		expect(messages.assistant_access_denied_body()).toBe(
			englishMessages.assistant_access_denied_body()
		);
		expect(messages.assistant_usage_meter({ percent: 60, days: 30 })).toBe(
			'60 % du budget de 30 jours utilisé'
		);
	});

	it('applies overrides over the selected locale', () => {
		const messages = createChatMessages(
			{ assistant_access_denied_title: () => 'Titre personnalisé' },
			'fr'
		);
		expect(messages.assistant_access_denied_title()).toBe('Titre personnalisé');
		expect(messages.assistant_access_denied_body()).toBe(
			frenchMessages.assistant_access_denied_body()
		);
	});

	it('uses the mount catalog for relative-time copy', () => {
		const messages = createChatMessages({ common_time_just_now: () => "à l'instant" });
		expect(relativeTime(new Date(Date.now() - 1000), messages)).toBe("à l'instant");
	});

	it('uses French relative-time units', () => {
		const messages = createChatMessages(undefined, 'fr');
		expect(relativeTime(new Date(Date.now() - 5 * 60 * 1000), messages)).toBe('il y a 5 min');
	});
});
