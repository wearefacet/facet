// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { beforeEach, describe, expect, it, vi } from 'vitest';
import { apiFetch } from '$lib/session.svelte';
import { HttpAssistantDriver } from './http-assistant-driver.js';
import type { Turn } from './types.js';

vi.mock('$lib/session.svelte', () => ({ apiFetch: vi.fn() }));

const mockApiFetch = vi.mocked(apiFetch);

function makeTurn(idx: number): Turn {
	return {
		id: `turn-${idx}`,
		conversation_id: 'conversation-1',
		idx,
		request_messages: [{ role: 'user', content: `Question ${idx}` }],
		response_messages: [{ role: 'assistant', content: `Answer ${idx}` }],
		status: 'done',
		usage: { prompt_tokens: 1, completion_tokens: 1, total_tokens: 2 },
		finish_reason: 'stop',
		error: null,
		turn_token: null,
		created_at: '2026-12-20T00:00:00.000Z'
	};
}

function jsonResponse(body: unknown): Response {
	return new Response(JSON.stringify(body), {
		status: 200,
		headers: { 'Content-Type': 'application/json' }
	});
}

describe('HttpAssistantDriver listTurns', () => {
	beforeEach(() => {
		mockApiFetch.mockReset();
	});

	it('loads 101 turns across pages in order without duplicates', async () => {
		const turns = Array.from({ length: 101 }, (_, index) => makeTurn(index + 1));
		mockApiFetch.mockImplementation((input) => {
			const url = String(input);
			if (url === '/Api/assistant/conversations/conversation-1/turns') {
				return Promise.resolve(
					jsonResponse({
						data: turns.slice(0, 100),
						meta: { count: 100, more: true, next_cursor: 'page-2' }
					})
				);
			}
			if (url === '/Api/assistant/conversations/conversation-1/turns?cursor=page-2') {
				return Promise.resolve(
					jsonResponse({
						data: [turns[99]!, turns[100]!],
						meta: { count: 2, more: false, next_cursor: null }
					})
				);
			}
			return Promise.reject(new Error(`Unexpected URL: ${url}`));
		});

		const result = await new HttpAssistantDriver().listTurns('conversation-1');

		expect(result.map((turn) => turn.id)).toEqual(turns.map((turn) => turn.id));
		expect(result).toHaveLength(101);
		expect(new Set(result.map((turn) => turn.id)).size).toBe(101);
		expect(result.at(-1)?.response_messages[0]?.content).toBe('Answer 101');
		expect(mockApiFetch).toHaveBeenCalledTimes(2);
	});

	it('accepts a legacy single-page response without cursor metadata', async () => {
		mockApiFetch.mockResolvedValue(
			jsonResponse({ data: [makeTurn(1)], meta: { count: 1, more: false } })
		);

		await expect(new HttpAssistantDriver().listTurns('conversation-1')).resolves.toEqual([
			makeTurn(1)
		]);
		expect(mockApiFetch).toHaveBeenCalledTimes(1);
	});

	it('rejects a page that reports more results without a cursor', async () => {
		mockApiFetch.mockResolvedValue(
			jsonResponse({ data: [makeTurn(1)], meta: { count: 1, more: true } })
		);

		await expect(new HttpAssistantDriver().listTurns('conversation-1')).rejects.toThrow(
			'more results without a next cursor'
		);
	});

	it('rejects a repeated cursor instead of looping forever', async () => {
		mockApiFetch.mockImplementation(() =>
			Promise.resolve(
				jsonResponse({
					data: [],
					meta: { count: 0, more: true, next_cursor: 'same-cursor' }
				})
			)
		);

		await expect(new HttpAssistantDriver().listTurns('conversation-1')).rejects.toThrow(
			'repeated a cursor'
		);
		expect(mockApiFetch).toHaveBeenCalledTimes(2);
	});
});
