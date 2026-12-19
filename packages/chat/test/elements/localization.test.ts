// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { beforeEach, describe, expect, it, vi } from 'vitest';
import { HttpAssistantError } from '../../src/driver/errors.js';
import {
	createMockAssistant,
	MOCK_APP_ID,
	MockAssistantDriver,
	type CreateAppConversationInput
} from '../../src/index.js';
import {
	cleanupDom,
	clickSend,
	createInlineElement,
	createWindowElement,
	importElements,
	typeMessage
} from './helpers.js';

beforeEach(() => {
	cleanupDom();
});

describe('localized UI messages', () => {
	it('uses built-in French across the rail and composer', async () => {
		await importElements();
		const el = createInlineElement({ appId: MOCK_APP_ID, driver: createMockAssistant() });
		el.setAttribute('locale', 'fr');
		document.body.appendChild(el);

		await vi.waitFor(() => {
			expect(el.shadowRoot?.querySelector('textarea')?.placeholder).toBe('Saisissez un message…');
		});
		expect(el.shadowRoot?.querySelector('.cl-title')?.textContent).toBe('Conversations');
		expect(el.shadowRoot?.textContent).toContain(
			'Sélectionnez une conversation à gauche, ou démarrez-en une nouvelle.'
		);
		expect(el.shadowRoot?.querySelector('.send')?.getAttribute('aria-label')).toBe(
			'Envoyer le message'
		);
	});

	it('keeps each mount isolated across the rail and composer', async () => {
		await importElements();
		const first = createInlineElement({
			appId: MOCK_APP_ID,
			driver: createMockAssistant(),
			messages: {
				assistant_conversations_title: () => 'Premières conversations',
				assistant_empty_hint: () => 'Premier état vide',
				assistant_input_placeholder: () => 'Premier message…'
			}
		});
		const second = createInlineElement({
			appId: MOCK_APP_ID,
			driver: createMockAssistant(),
			messages: {
				assistant_conversations_title: () => 'Deuxièmes conversations',
				assistant_empty_hint: () => 'Deuxième état vide',
				assistant_input_placeholder: () => 'Deuxième message…'
			}
		});
		document.body.append(first, second);

		await vi.waitFor(() => {
			expect(first.shadowRoot?.querySelector('textarea')?.placeholder).toBe('Premier message…');
			expect(second.shadowRoot?.querySelector('textarea')?.placeholder).toBe('Deuxième message…');
		});
		expect(first.shadowRoot?.querySelector('.cl-title')?.textContent).toBe(
			'Premières conversations'
		);
		expect(second.shadowRoot?.querySelector('.cl-title')?.textContent).toBe(
			'Deuxièmes conversations'
		);
		expect(first.shadowRoot?.textContent).toContain('Premier état vide');
		expect(first.shadowRoot?.textContent).not.toContain('Deuxième état vide');
		expect(second.shadowRoot?.textContent).toContain('Deuxième état vide');
	});

	it('uses the built-in French denial state', async () => {
		await importElements();
		class DeniedDriver extends MockAssistantDriver {
			override createAppConversation(): ReturnType<MockAssistantDriver['createAppConversation']> {
				return Promise.reject(
					new HttpAssistantError(403, 'Forbidden', 'assistant disabled for app')
				);
			}
		}
		const el = createInlineElement({
			appId: MOCK_APP_ID,
			driver: new DeniedDriver(),
			locale: 'fr'
		});
		document.body.appendChild(el);

		await vi.waitFor(() => expect(el.shadowRoot?.querySelector('textarea')).toBeTruthy());
		typeMessage(el.shadowRoot!, 'hello?');
		clickSend(el.shadowRoot!);

		await vi.waitFor(() => {
			expect(el.shadowRoot?.querySelector('.denied-title')?.textContent).toBe(
				'Assistant indisponible'
			);
		});
		expect(el.shadowRoot?.querySelector('.denied-body')?.textContent).toBe(
			"L'assistant n'est pas activé pour cette app, ou votre rôle n'inclut pas l'accès à l'assistant."
		);
	});

	it('localizes the floating window chrome', async () => {
		await importElements();
		const el = createWindowElement({
			appId: MOCK_APP_ID,
			driver: createMockAssistant(),
			locale: 'fr',
			messages: { assistant_title: () => 'Assistant localisé' }
		});
		document.body.appendChild(el);

		await vi.waitFor(() => expect(el.shadowRoot?.querySelector('.assistant-window')).toBeTruthy());
		expect(el.shadowRoot?.querySelector('.assistant-window')?.getAttribute('aria-label')).toBe(
			'Assistant localisé'
		);
		expect(el.shadowRoot?.querySelector('.window-header')?.getAttribute('aria-label')).toBe(
			"Commandes de la fenêtre de l'assistant"
		);
		expect(el.shadowRoot?.querySelector('button[aria-label="Agrandir l\'assistant"]')).toBeTruthy();
		expect(el.shadowRoot?.querySelector('button[aria-label="Fermer l\'assistant"]')).toBeTruthy();
	});

	it('keeps the UI locale separate from the backend language payload', async () => {
		await importElements();
		class LanguageDriver extends MockAssistantDriver {
			received: CreateAppConversationInput | undefined;

			override createAppConversation(input: CreateAppConversationInput = {}) {
				this.received = input;
				return super.createAppConversation(input);
			}
		}
		const driver = new LanguageDriver();
		const el = createInlineElement({
			appId: MOCK_APP_ID,
			driver,
			language: 'en-GB',
			locale: 'fr'
		});
		document.body.appendChild(el);

		await vi.waitFor(() => {
			expect(el.shadowRoot?.querySelector('textarea')?.placeholder).toBe('Saisissez un message…');
		});
		typeMessage(el.shadowRoot!, 'hello');
		clickSend(el.shadowRoot!);

		await vi.waitFor(() => expect(driver.received).toEqual({ language: 'en-GB' }));
	});
});
