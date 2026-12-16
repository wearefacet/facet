// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

// Non-terminal stdin must never leave a question hanging. A prompt at EOF
// rejects with `PromptError` at once; a pending question rejects when stdin
// closes; piped lines still answer, one per question — the path `init`
// documents.

import { PassThrough, Readable } from 'node:stream';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { PromptError, prompt } from '../src/commands/context.js';

const originalStdin = process.stdin;

afterEach(() => {
	Object.defineProperty(process, 'stdin', { value: originalStdin, configurable: true });
	vi.restoreAllMocks();
});

/** Replaces stdin with a closed stream that yields `input`, then EOF. */
function stubStdin(input: string): void {
	const stream = Readable.from(input === '' ? [] : [input]);
	Object.defineProperty(process, 'stdin', { value: stream, configurable: true });
}

/** Replaces stdin with a still-open pipe the test controls. */
function stubOpenStdin(options: { isTTY?: boolean } = {}): PassThrough {
	const stream = new PassThrough();
	if (options.isTTY === true) {
		(stream as unknown as { isTTY: boolean }).isTTY = true;
	}
	Object.defineProperty(process, 'stdin', { value: stream, configurable: true });
	return stream;
}

describe('prompt on non-terminal stdin', () => {
	it('rejects with PromptError at once when stdin is already at EOF', async () => {
		stubStdin('');

		await expect(prompt('Store an API key for this project?')).rejects.toThrow(PromptError);
		await expect(
			prompt('Store an API key for this project?', undefined, 'Pass --yes or --no-key.')
		).rejects.toThrow(
			'Cannot ask "Store an API key for this project?" — stdin is not a terminal. Pass --yes or --no-key.'
		);
	});

	it('names the question in the error', async () => {
		stubStdin('');

		await expect(prompt('Facet URL')).rejects.toThrow('Cannot ask "Facet URL"');
	});

	it('rejects a pending question when stdin closes', async () => {
		const stream = stubOpenStdin();

		const pending = prompt('Store an API key for this project?', undefined, 'Pass --yes.');
		stream.end();

		await expect(pending).rejects.toThrow(PromptError);
	});

	it('rejects a pending terminal question when stdin closes', async () => {
		const stream = stubOpenStdin({ isTTY: true });

		const pending = prompt('Store an API key for this project?');
		stream.end();

		await expect(pending).rejects.toThrow(PromptError);
	});

	it('answers one question per piped line', async () => {
		stubStdin('facet.example.com\n');

		await expect(prompt('Facet URL')).resolves.toBe('facet.example.com');
	});

	it('falls back when a piped line is empty', async () => {
		stubStdin('\n');

		await expect(prompt('Facet URL', 'https://fallback.example.com')).resolves.toBe(
			'https://fallback.example.com'
		);
	});

	it('feeds several questions in arrival order from one pipe', async () => {
		stubStdin('slug\ndist\nhttps://facet.example.com\n');

		await expect(prompt('App slug')).resolves.toBe('slug');
		await expect(prompt('Build folder')).resolves.toBe('dist');
		await expect(prompt('Server URL')).resolves.toBe('https://facet.example.com');
	});

	it('rejects the next question after the piped lines run out', async () => {
		stubStdin('slug\n');

		await expect(prompt('App slug')).resolves.toBe('slug');
		await expect(prompt('Build folder')).rejects.toThrow(PromptError);
	});
});
