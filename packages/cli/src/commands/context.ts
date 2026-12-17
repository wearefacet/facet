// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { createApi, type FacetApi } from '../api.js';
import { loadConfig, resolveTarget, type FacetConfig, type ResolvedTarget } from '../config.js';
import { createInterface } from 'node:readline/promises';

/** Everything a command needs to talk to one Facet instance. */
export interface CommandContext {
	config: FacetConfig;
	/** The target this run points at, with the name that selected it. */
	target: ResolvedTarget;
	/** The instance URL, without the target wrapper. */
	instanceUrl: string;
	api: FacetApi;
}

/**
 * Loads the project config and picks the target: `--target <name>` first,
 * then `defaultTarget`. Raises `ConfigError` for every failure the user
 * can fix.
 */
export function loadContext(root: string, targetName?: string): CommandContext {
	const config = loadConfig(root);
	const target = resolveTarget(config, targetName);
	return {
		config,
		target,
		instanceUrl: target.url,
		api: createApi(target.url, fetch, root)
	};
}

/** Asks the user one question and returns the trimmed answer. */
export type PromptFn = (question: string, fallback?: string, hint?: string) => Promise<string>;

/**
 * Raised when a question cannot be asked or stays unanswered. A prompt on a
 * non-terminal stdin, or one that was pending when stdin closed, must fail
 * the run — never exit 0 with the question skipped.
 *
 * `hint` names the flag that answers the question, so an agent reading the
 * error knows the non-interactive escape hatch.
 */
export class PromptError extends Error {
	constructor(question: string, hint?: string) {
		const suffix = hint !== undefined && hint !== '' ? ` ${hint}` : '';
		super(`Cannot ask "${question}" — stdin is not a terminal.${suffix}`);
		this.name = 'PromptError';
	}
}

/**
 * Reads piped stdin once and hands its lines to every question, in arrival
 * order. A question asked after EOF, or one still pending when EOF arrives,
 * rejects with `PromptError` — `readline/promises` would otherwise never
 * settle and the process would exit 0 in silence.
 */
interface PipeReader {
	/** Lines captured but not yet consumed by a question. */
	lines: string[];
	/** True once stdin ended. */
	closed: boolean;
	/** Questions waiting for the next line or for EOF. FIFO. */
	waiters: Array<(line: string | undefined) => void>;
	/** The stream this reader was built on — a new stdin means a new reader. */
	stream: NodeJS.ReadableStream;
}

let pipeReader: PipeReader | undefined;

function readerFor(stream: NodeJS.ReadableStream): PipeReader {
	if (pipeReader !== undefined && pipeReader.stream === stream) {
		return pipeReader;
	}
	const reader: PipeReader = { lines: [], closed: false, waiters: [], stream };
	const readline = createInterface({ input: stream, terminal: false });
	readline.on('line', (line) => {
		reader.lines.push(line);
		settleWaiters(reader);
	});
	readline.on('close', () => {
		reader.closed = true;
		settleWaiters(reader);
	});
	readline.on('error', () => {
		reader.closed = true;
		settleWaiters(reader);
	});
	pipeReader = reader;
	return reader;
}

/** Hands each waiting question the next line, or the EOF verdict, in order. */
function settleWaiters(reader: PipeReader): void {
	while (reader.waiters.length > 0) {
		if (reader.lines.length > 0) {
			const settle = reader.waiters.shift() as (line: string | undefined) => void;
			settle(reader.lines.shift());
		} else if (reader.closed) {
			const settle = reader.waiters.shift() as (line: string | undefined) => void;
			settle(undefined);
		} else {
			break;
		}
	}
}

/**
 * Asks one question through readline, pre-filled with the fallback.
 *
 * A terminal keeps the interactive behavior. Piped stdin keeps the
 * line-per-question path `init` documents. Any other non-terminal stdin —
 * EOF at once, or closed before an answer arrives — rejects with
 * `PromptError` naming the question and the flag that answers it.
 */
export function prompt(question: string, fallback?: string, hint?: string): Promise<string> {
	const suffix = fallback !== undefined && fallback !== '' ? ` [${fallback}]` : '';
	if (process.stdin.isTTY !== true) {
		return promptPiped(question, fallback, hint);
	}
	return promptTty(question, suffix, fallback, hint);
}

/** The terminal path: one interface per question, rejected on close. */
function promptTty(
	question: string,
	suffix: string,
	fallback: string | undefined,
	hint?: string
): Promise<string> {
	const readline = createInterface({ input: process.stdin, output: process.stdout });
	const answer = readline.question(`${question}${suffix}: `).then((value) => {
		return value.trim() || (fallback ?? '');
	});
	// `question()` never settles when stdin closes under it (Node keeps the
	// promise pending). A close therefore rejects through this side race.
	const closed = new Promise<never>((_, reject) => {
		readline.once('close', () => reject(new PromptError(question, hint)));
	});
	return Promise.race([answer, closed]).finally(() => readline.close());
}

/** The piped / non-terminal path: one persistent line reader, EOF rejects. */
function promptPiped(
	question: string,
	fallback: string | undefined,
	hint?: string
): Promise<string> {
	const reader = readerFor(process.stdin);
	return new Promise<string>((resolve, reject) => {
		const settle = (line: string | undefined) => {
			if (line === undefined) {
				reject(new PromptError(question, hint));
				return;
			}
			resolve(line.trim() || (fallback ?? ''));
		};
		if (reader.lines.length > 0) {
			settle(reader.lines.shift());
			return;
		}
		if (reader.closed) {
			settle(undefined);
			return;
		}
		reader.waiters.push(settle);
	});
}

/** Asks a yes/no question. Anything but `y`/`yes` means no. */
export async function confirm(
	question: string,
	promptFn: PromptFn = prompt,
	hint?: string
): Promise<boolean> {
	const answer = (await promptFn(`${question} (y/N)`, undefined, hint)).toLowerCase();
	return answer === 'y' || answer === 'yes';
}

/** Asks a yes/no question that takes yes on a bare Enter. */
export async function confirmDefaultYes(
	question: string,
	promptFn: PromptFn = prompt,
	hint?: string
): Promise<boolean> {
	const answer = (await promptFn(`${question} (Y/n)`, undefined, hint)).toLowerCase();
	return answer !== 'n' && answer !== 'no';
}
