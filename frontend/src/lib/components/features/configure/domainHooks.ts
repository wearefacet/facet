// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Domain hooks — pure model rules for the domain editor's hooks tab.
 *
 * Hooks live in the `hooks` array on the `core.Domain` document. The wire
 * shape and the runtime rules are the backend's (see
 * `doc/backend/hooks.md`): an `event` hook fires on source mutations, a
 * `schedule` hook fires on a 5-field cron schedule (UTC). This module holds
 * the array working copy (`HookRow`), the parse/compose pair, and the two
 * client-side authoring hints (required Lua export, cron shape) so the
 * Vitest `server` project can test them in plain Node. The backend
 * `Hooks::Validator` stays the hard gate — the hints only surface the
 * common mistakes before the save round-trip.
 */
import * as m from '$lib/paraglide/messages';
import { parseExportedSymbols } from '$lib/doctype/lua-symbols.js';
import { nextUniqueKey } from '$lib/doctype/keys.js';

/** Source selector of an `event` hook — which mutations fire it. */
export interface DomainHookSource {
	/** Source domain id. Required by the backend for event hooks. */
	domain: string;
	/** One doctype of the source domain; omitted = every doctype. */
	doc_type?: string;
	/** Event names to match; omitted = all events. */
	events?: string[];
}

/** One hook on `core.Domain.content.hooks` (the stored wire shape). */
export interface DomainHook {
	id: string;
	kind: 'event' | 'schedule';
	script: string;
	/** `event` hooks only. */
	source?: DomainHookSource;
	/** `schedule` hooks only — 5-field cron expression, UTC. */
	schedule?: string;
}

export type HookKind = 'event' | 'schedule';

/**
 * Working-copy row of a hook. The stored document holds the event trigger
 * as a nested `source` object and the schedule as a sibling key; the flat
 * row survives kind switches and per-field binds without null checks.
 * `hookRowsFromList` is the inverse of `composeHooks` for every shape the
 * editor itself produces.
 */
export interface HookRow {
	id: string;
	kind: HookKind;
	script: string;
	/** `event` hooks — the source domain (the backend requires it). */
	sourceDomain: string;
	/** `event` hooks — optional doctype restriction. */
	sourceDocType: string;
	/** `event` hooks — event names; empty means all events. */
	sourceEvents: string[];
	/** `schedule` hooks — the cron expression. */
	schedule: string;
}

/** The Lua export each hook kind must carry (mirrors `Hooks::Validator`). */
export function requiredExport(kind: HookKind): 'on_event' | 'on_schedule' {
	return kind === 'schedule' ? 'on_schedule' : 'on_event';
}

/** Starter script for a new hook — the module shape the validator expects. */
export function defaultHookScript(kind: HookKind): string {
	if (kind === 'schedule') {
		return [
			'local export = {}',
			'',
			'function export.on_schedule(ctx)',
			'  -- ctx.scheduled_at holds the UTC instant this fire was due.',
			'  -- document.* writes land in the owning domain.',
			'end',
			'',
			'return export'
		].join('\n');
	}
	return [
		'local export = {}',
		'',
		'function export.on_event(ctx)',
		'  -- ctx.event = { domain, doc_type, event, doc_id, content }',
		'  -- content holds the source document fields.',
		'end',
		'',
		'return export'
	].join('\n');
}

/** A fresh working-copy row: unique `hook_N` id, event kind, starter script. */
export function newHookRow(existing: HookRow[]): HookRow {
	return {
		id: nextUniqueKey(
			existing.map((r) => r.id),
			'hook'
		),
		kind: 'event',
		script: defaultHookScript('event'),
		sourceDomain: '',
		sourceDocType: '',
		sourceEvents: [],
		schedule: ''
	};
}

/** Build the working-copy rows from the stored `hooks` array. Missing
 *  parts fall back to empty values so the editor renders and mutates each
 *  row without null-checks. A stored `events: []` (match-nothing at
 *  runtime) reads back as an empty chip list — the editor cannot express
 *  match-nothing, so the next save normalizes it to the omitted form
 *  (all events). */
export function hookRowsFromList(hooks: DomainHook[] | undefined): HookRow[] {
	return (hooks ?? []).map((hook) => ({
		id: hook.id ?? '',
		kind: hook.kind === 'schedule' ? 'schedule' : 'event',
		script: hook.script ?? '',
		sourceDomain: hook.source?.domain ?? '',
		sourceDocType: hook.source?.doc_type ?? '',
		sourceEvents: hook.source?.events ?? [],
		schedule: hook.schedule ?? ''
	}));
}

/** Rebuild the `hooks` array the backend expects from the working-copy
 *  rows. An event hook carries `source` always (the backend requires the
 *  domain) and omits `doc_type` / `events` when empty — the omitted form
 *  means all events at runtime. Called on save; the caller assigns the
 *  result to the domain document. */
export function composeHooks(rows: HookRow[]): DomainHook[] {
	const out: DomainHook[] = [];
	for (const row of rows) {
		if (row.kind === 'schedule') {
			out.push({ id: row.id, kind: 'schedule', script: row.script, schedule: row.schedule });
			continue;
		}
		const source: DomainHookSource = { domain: row.sourceDomain };
		if (row.sourceDocType) source.doc_type = row.sourceDocType;
		if (row.sourceEvents.length > 0) source.events = [...row.sourceEvents];
		out.push({ id: row.id, kind: 'event', script: row.script, source });
	}
	return out;
}

/** Compact trigger label for the rail: `domain` or `domain.doc_type`. */
export function hookSourceLabel(row: Pick<HookRow, 'sourceDomain' | 'sourceDocType'>): string {
	const dom = row.sourceDomain.trim();
	if (!dom) return '—';
	const dt = row.sourceDocType.trim();
	return dt ? `${dom}.${dt}` : dom;
}

/** The client-side authoring hint for the required Lua export. Returns a
 *  message only when the script parses and exports functions but not the
 *  required one — a script that does not parse (or exports nothing) stays
 *  silent here; the backend reports those at save time. */
export function missingExportError(row: Pick<HookRow, 'kind' | 'script'>): string | undefined {
	const symbols = parseExportedSymbols(row.script, undefined);
	if (symbols.length === 0) return undefined;
	const required = requiredExport(row.kind);
	if (!symbols.some((sym) => sym.name === required)) {
		return m.configure_domains_hook_missing_export({ name: required });
	}
	return undefined;
}

// Mirrors `Hooks::Validator`'s restrictiveness: 5 whitespace-separated
// fields, each `*`, `*/n`, `n`, `n-m`, `n/s`, `n-m/s`, or a comma list of
// these. No `@` macros, no `L` / `W` / `#` modifiers.
const CRON_FIELD = '(\\*(?:/\\d+)?|\\d+(?:-\\d+)?(?:/\\d+)?)';
const CRON_SHAPE = new RegExp(`^${CRON_FIELD}(?:,${CRON_FIELD})*$`);

/** The client-side authoring hint for the schedule cron expression.
 *  Returns a message when the shape does not match the backend's
 *  restricted form. An empty value stays silent — the backend's
 *  required-field check owns that case. */
export function cronShapeError(schedule: string): string | undefined {
	const trimmed = schedule.trim();
	if (!trimmed) return undefined;
	const fields = trimmed.split(/\s+/);
	if (fields.length === 5 && fields.every((f) => CRON_SHAPE.test(f))) return undefined;
	return m.configure_domains_hook_cron_error();
}
