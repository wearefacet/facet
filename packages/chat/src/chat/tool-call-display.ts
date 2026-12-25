// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import type { ChatMessages } from '../messages.js';

/**
 * Display metadata for one resolved tool call.
 *
 * The streaming layer delivers a `tool_call` chunk pair (`running` then
 * `ok` / `error`). The terminal chunk carries the tool output in `result`.
 * This module turns that output plus the tool name into a short human
 * sentence and an icon key. The technical trace (`name`, `detail`, `result`)
 * stays available for the expanded body.
 *
 * Ported from the main application's `frontend/src/lib/assistant/tool-call-display.ts`.
 * The package has no module-level message catalog, so the catalog is passed in
 * as the `m` parameter instead of imported.
 */
export type ToolCallTone = 'ok' | 'warn' | 'danger' | 'running';

export type ToolCallIcon =
	| 'plus'
	| 'pencil'
	| 'trash'
	| 'search'
	| 'list'
	| 'eye'
	| 'shield'
	| 'book'
	| 'compass'
	| 'link'
	| 'history'
	| 'upload'
	| 'download'
	| 'layers'
	| 'user'
	| 'activity'
	| 'wrench';

export interface ToolCallDisplay {
	/** Bold human sentence for the summary row. */
	label: string;
	/** Muted subject or count shown after the label (display name, id, count). */
	context?: string;
	/** Icon key — the component maps it to its icon set. */
	icon: ToolCallIcon;
	/** Short right-side status text (`Done`, `Failed`, `1 issue`, …). */
	statusLabel: string;
	/** Visual tone for the status and icon tile. */
	tone: ToolCallTone;
}

export interface DescribeToolCallInput {
	name: string;
	result?: string;
	status: 'running' | 'ok' | 'error';
}

/** Result payload fields extracted from the `{ok, data}` tool envelope. */
interface ToolResultPayload {
	/** The tool's own payload, with the registry `{data, meta}` unwrapped. */
	data: unknown;
	/** Registry/system metadata when the payload carries it. */
	meta: Record<string, unknown> | null;
}

const TOOL_ICONS: Readonly<Record<string, ToolCallIcon>> = {
	list_domains: 'list',
	list_doctypes: 'list',
	get_schema: 'eye',
	whoami: 'user',
	get_doctype: 'eye',
	get_domain: 'eye',
	list_documents: 'list',
	get_document: 'eye',
	list_document_views: 'list',
	get_document_view: 'eye',
	list_collection_views: 'list',
	get_collection_view: 'eye',
	check_doctype: 'shield',
	check_domain: 'shield',
	read_skill: 'book',
	create_doctype: 'plus',
	update_doctype: 'pencil',
	delete_doctype: 'trash',
	create_document_view: 'plus',
	update_document_view: 'pencil',
	delete_document_view: 'trash',
	create_collection_view: 'plus',
	update_collection_view: 'pencil',
	delete_collection_view: 'trash',
	create_document: 'plus',
	update_document: 'pencil',
	delete_document: 'trash',
	aggregate_documents: 'activity',
	resolve_refs: 'link',
	search_documents: 'search',
	call_action: 'activity',
	batch: 'layers',
	create_sidecar: 'plus',
	list_sidecars: 'list',
	list_mutations: 'history',
	get_links: 'link',
	get_backrefs: 'link',
	request_artifact_upload: 'upload',
	get_artifact: 'download',
	list_artifact_refs: 'link',
	go_to_page: 'compass',
	navigate: 'compass',
	show_documents: 'eye',
	preview_view: 'eye'
};

/** Icon key for a tool name. Unknown tools keep the generic wrench. */
export function iconForTool(name: string): ToolCallIcon {
	return TOOL_ICONS[name] ?? 'wrench';
}

/**
 * Describes one tool call for `ToolCallBar`. Uses the resolved `result`
 * JSON when available; hides the technical `detail` and raw payload inside
 * the expanded body. The message catalog `m` supplies every human string.
 */
export function describeToolCall(
	{ name, result, status }: DescribeToolCallInput,
	m: ChatMessages
): ToolCallDisplay {
	const icon = iconForTool(name);

	if (status === 'running') {
		return {
			label: m.assistant_tool_working(),
			icon,
			statusLabel: m.assistant_tool_running(),
			tone: 'running'
		};
	}

	const parsed = status === 'ok' ? parseToolResult(result) : null;
	const described = labelForTool(name, parsed, m) ?? {
		label: m.assistant_tool_fallback({ tool: humanizeToolName(name) })
	};

	if (status === 'error') {
		return {
			...described,
			icon,
			statusLabel: m.assistant_tool_error(),
			tone: 'danger'
		};
	}

	const issueCount = isCheckTool(name)
		? issueCountFor(name, parsed?.data, parsed?.meta ?? null)
		: undefined;
	if (issueCount !== undefined && issueCount > 0) {
		return {
			...described,
			icon,
			statusLabel:
				issueCount === 1
					? m.assistant_tool_issue_singular({ count: issueCount })
					: m.assistant_tool_issue_plural({ count: issueCount }),
			tone: 'warn'
		};
	}

	return {
		...described,
		icon,
		statusLabel: m.assistant_tool_ok(),
		tone: 'ok'
	};
}

// ── Result parsing ───────────────────────────────────────────────────────────

function parseToolResult(result?: string): ToolResultPayload | null {
	if (!result) return null;
	let parsed: unknown;
	try {
		parsed = JSON.parse(result);
	} catch {
		return null;
	}
	if (!isRecord(parsed) || parsed.ok === false) return null;

	const envelope = parsed.data;
	if (isRecord(envelope) && 'data' in envelope && 'meta' in envelope && isRecord(envelope.meta)) {
		return { data: envelope.data, meta: envelope.meta };
	}
	return {
		data: envelope,
		meta: isRecord(parsed.meta) ? parsed.meta : null
	};
}

function isRecord(value: unknown): value is Record<string, unknown> {
	return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function asString(value: unknown): string | undefined {
	return typeof value === 'string' && value.trim().length > 0 ? value : undefined;
}

function asNumber(value: unknown): number | undefined {
	return typeof value === 'number' && Number.isFinite(value) ? value : undefined;
}

function asArray(value: unknown): unknown[] | undefined {
	return Array.isArray(value) ? value : undefined;
}

// ── Result projection ────────────────────────────────────────────────────────

interface SubjectParts {
	doctype?: string;
	name?: string;
	id?: string;
}

function subjectParts(payload: ToolResultPayload | null): SubjectParts {
	if (!payload) return {};
	const data = isRecord(payload.data) ? payload.data : {};
	const meta = payload.meta ?? {};
	const content = isRecord(data.content) ? data.content : null;

	const doctype =
		asString(meta.doc_type) ??
		asString(data.doctype) ??
		asString(data.parent_doctype) ??
		asString(data.doctype_id);
	const name =
		asString(meta.display_name) ??
		asString(data.display_name) ??
		asString(data.name) ??
		asString(data.title) ??
		contentLabel(content);
	const id = asString(meta.id) ?? asString(data.doc_id) ?? asString(data.id);
	return { doctype, name, id };
}

function contentLabel(content: Record<string, unknown> | null): string | undefined {
	if (!content) return undefined;
	for (const key of ['name', 'title', 'label', 'email', 'account', 'full_name']) {
		const value = asString(content[key]);
		if (value) return value;
	}
	return undefined;
}

function documentContext(payload: ToolResultPayload | null): string | undefined {
	const { doctype, name, id } = subjectParts(payload);
	const subject = name ?? id;
	return joinParts([humanizeIdentifier(doctype), subject]);
}

function doctypeContext(payload: ToolResultPayload | null): string | undefined {
	const { doctype } = subjectParts(payload);
	if (doctype) return humanizeIdentifier(doctype);
	const data = isRecord(payload?.data) ? payload.data : {};
	return asString(data.doctype_id) ?? asString(data.id);
}

function viewContext(payload: ToolResultPayload | null): string | undefined {
	const data = isRecord(payload?.data) ? payload.data : {};
	return joinParts([
		humanizeIdentifier(asString(data.parent_doctype)),
		asString(data.doc_id) ?? asString(data.id)
	]);
}

function countFrom(payload: ToolResultPayload | null): number | undefined {
	if (!payload) return undefined;
	const metaTotal = asNumber(payload.meta?.total);
	if (metaTotal !== undefined) return metaTotal;

	const data = payload.data;
	const record = isRecord(data) ? data : null;
	const list =
		asArray(data) ??
		asArray(record?.items) ??
		asArray(record?.domains) ??
		asArray(record?.doctypes) ??
		asArray(record?.rendered) ??
		asArray(record?.ops);
	if (list) return list.length;
	return asNumber(record?.total);
}

function resultCountLabel(count: number | undefined, m: ChatMessages): string | undefined {
	if (count === undefined) return undefined;
	return count === 1
		? m.assistant_tool_count_singular({ count })
		: m.assistant_tool_count_plural({ count });
}

function isCheckTool(name: string): boolean {
	return name === 'check_domain' || name === 'check_doctype';
}

function issueCountFor(
	name: string,
	data: unknown,
	meta: Record<string, unknown> | null
): number | undefined {
	const payload: ToolResultPayload | null =
		data === undefined && meta === null ? null : { data, meta };
	if (!payload || !isRecord(payload.data)) return undefined;
	const body = payload.data;

	if (name === 'check_doctype') {
		const issues = asArray(body.issues);
		if (issues) return issues.length;
		return asNumber(body.issue_count);
	}

	if (name === 'check_domain') {
		const domainIssues = asArray(body.domain_issues) ?? [];
		const doctypes = asArray(body.doctypes) ?? [];
		let total = domainIssues.length;
		for (const item of doctypes) {
			if (!isRecord(item)) continue;
			const count = asNumber(item.issue_count) ?? asArray(item.issues)?.length;
			if (count !== undefined) total += count;
		}
		return total;
	}

	return undefined;
}

function checkContext(issueCount: number | undefined, m: ChatMessages): string | undefined {
	if (issueCount === undefined) return undefined;
	return issueCount > 0 ? m.assistant_tool_check_found_issues() : m.assistant_tool_check_clean();
}

// ── Human labels ─────────────────────────────────────────────────────────────

interface ToolLabel {
	label: string;
	context?: string;
}

function labelForTool(
	name: string,
	payload: ToolResultPayload | null,
	m: ChatMessages
): ToolLabel | null {
	const data = isRecord(payload?.data) ? payload.data : {};
	const count = resultCountLabel(countFrom(payload), m);

	switch (name) {
		case 'list_domains':
			return { label: m.assistant_tool_list_domains(), context: count };
		case 'list_doctypes':
			return { label: m.assistant_tool_list_doctypes(), context: count };
		case 'get_schema':
			return {
				label: m.assistant_tool_get_schema(),
				context: joinParts([humanizeIdentifier(asString(data.doctype)), asString(data.domain)])
			};
		case 'whoami':
			return { label: m.assistant_tool_whoami() };
		case 'get_doctype':
			return { label: m.assistant_tool_get_doctype(), context: doctypeContext(payload) };
		case 'get_domain':
			return {
				label: m.assistant_tool_get_domain(),
				context: asString(data.id) ?? asString(data.domain)
			};
		case 'list_documents':
			return { label: m.assistant_tool_list_documents(), context: count };
		case 'get_document':
			return { label: m.assistant_tool_get_document(), context: documentContext(payload) };
		case 'list_document_views':
			return { label: m.assistant_tool_list_document_views(), context: count };
		case 'get_document_view':
			return { label: m.assistant_tool_get_document_view(), context: viewContext(payload) };
		case 'list_collection_views':
			return { label: m.assistant_tool_list_collection_views(), context: count };
		case 'get_collection_view':
			return {
				label: m.assistant_tool_get_collection_view(),
				context: asString(data.name) ?? asString(data.doc_id)
			};
		case 'check_doctype': {
			const issues = issueCountFor(name, payload?.data, payload?.meta ?? null);
			return { label: m.assistant_tool_check_doctype(), context: checkContext(issues, m) };
		}
		case 'check_domain': {
			const issues = issueCountFor(name, payload?.data, payload?.meta ?? null);
			return { label: m.assistant_tool_check_domain(), context: checkContext(issues, m) };
		}
		case 'read_skill':
			return { label: m.assistant_tool_read_skill() };
		case 'create_doctype':
			return { label: m.assistant_tool_create_doctype(), context: doctypeContext(payload) };
		case 'update_doctype':
			return { label: m.assistant_tool_update_doctype(), context: doctypeContext(payload) };
		case 'delete_doctype':
			return { label: m.assistant_tool_delete_doctype(), context: doctypeContext(payload) };
		case 'create_document_view':
			return { label: m.assistant_tool_create_document_view(), context: viewContext(payload) };
		case 'update_document_view':
			return { label: m.assistant_tool_update_document_view(), context: viewContext(payload) };
		case 'delete_document_view':
			return { label: m.assistant_tool_delete_document_view(), context: viewContext(payload) };
		case 'create_collection_view':
			return {
				label: m.assistant_tool_create_collection_view(),
				context: joinParts([asString(data.name), asString(data.surface)])
			};
		case 'update_collection_view':
			return {
				label: m.assistant_tool_update_collection_view(),
				context: asString(data.doc_id) ?? asString(data.id)
			};
		case 'delete_collection_view':
			return {
				label: m.assistant_tool_delete_collection_view(),
				context: asString(data.doc_id) ?? asString(data.id)
			};
		case 'create_document':
			return { label: m.assistant_tool_create_document(), context: documentContext(payload) };
		case 'update_document':
			return { label: m.assistant_tool_update_document(), context: documentContext(payload) };
		case 'delete_document':
			return { label: m.assistant_tool_delete_document(), context: documentContext(payload) };
		case 'aggregate_documents':
			return { label: m.assistant_tool_aggregate_documents() };
		case 'resolve_refs':
			return { label: m.assistant_tool_resolve_refs(), context: count };
		case 'search_documents':
			return { label: m.assistant_tool_search_documents(), context: count };
		case 'call_action':
			return { label: m.assistant_tool_call_action(), context: documentContext(payload) };
		case 'batch': {
			const ops = asNumber(payload?.meta?.ops) ?? asNumber(data.ops);
			const context =
				ops === undefined
					? count
					: ops === 1
						? m.assistant_tool_changes_singular({ count: ops })
						: m.assistant_tool_changes_plural({ count: ops });
			return { label: m.assistant_tool_batch(), context };
		}
		case 'create_sidecar':
			return { label: m.assistant_tool_create_sidecar(), context: documentContext(payload) };
		case 'list_sidecars':
			return { label: m.assistant_tool_list_sidecars(), context: count };
		case 'list_mutations':
			return { label: m.assistant_tool_list_mutations(), context: count };
		case 'get_links':
			return { label: m.assistant_tool_get_links(), context: documentContext(payload) };
		case 'get_backrefs':
			return { label: m.assistant_tool_get_backrefs(), context: count };
		case 'request_artifact_upload':
			return {
				label: m.assistant_tool_request_artifact_upload(),
				context: asString(data.filename) ?? asString(payload?.meta?.filename)
			};
		case 'get_artifact':
			return {
				label: m.assistant_tool_get_artifact(),
				context: asString(data.filename) ?? asString(data.id)
			};
		case 'list_artifact_refs':
			return { label: m.assistant_tool_list_artifact_refs(), context: count };
		case 'go_to_page':
			return {
				label: m.assistant_tool_go_to_page(),
				context: pageLabel(asString(data.page) ?? asString(payload?.meta?.page), m)
			};
		case 'navigate':
			return {
				label: navigateLabel(asString(data.target) ?? asString(payload?.meta?.target), m),
				context: joinParts([
					humanizeIdentifier(asString(data.doctype)),
					asString(data.id) ?? asString(data.domain)
				])
			};
		case 'show_documents':
			return { label: m.assistant_tool_show_documents(), context: count };
		case 'preview_view':
			return { label: m.assistant_tool_preview_view() };
		default:
			return null;
	}
}

function navigateLabel(target: string | undefined, m: ChatMessages): string {
	if (target === 'document') return m.assistant_tool_get_document();
	if (target === 'collection') return m.assistant_tool_navigate_collection();
	if (target === 'domain') return m.assistant_tool_get_domain();
	return m.assistant_tool_navigate();
}

function pageLabel(page: string | undefined, m: ChatMessages): string | undefined {
	switch (page) {
		case 'overview':
			return m.assistant_tool_page_overview();
		case 'doctypes':
			return m.assistant_tool_page_doctypes();
		case 'check':
			return m.assistant_tool_page_check();
		case 'grants':
			return m.assistant_tool_page_grants();
		case 'doctype':
			return m.assistant_tool_page_doctype();
		case 'preview':
			return m.assistant_tool_page_preview();
		default:
			return page;
	}
}

// ── Formatting helpers ───────────────────────────────────────────────────────

function joinParts(parts: Array<string | undefined>): string | undefined {
	const out = parts.filter((part): part is string => Boolean(part && part.trim()));
	return out.length > 0 ? out.join(' ') : undefined;
}

/**
 * Turns a doctype identifier into readable words: `_06h.TodoMember` →
 * `TodoMember`, `TodoMember` → `Todo Member`. Keeps the result compact so it
 * sits next to the label.
 */
export function humanizeIdentifier(raw: string | undefined): string | undefined {
	if (!raw) return undefined;
	const bare = raw.includes('.') ? raw.slice(raw.lastIndexOf('.') + 1) : raw;
	if (!bare) return undefined;
	const words = bare
		.replace(/([a-z0-9])([A-Z])/g, '$1 $2')
		.replace(/[_-]+/g, ' ')
		.trim()
		.split(/\s+/)
		.filter(Boolean);
	if (words.length === 0) return undefined;
	return words
		.map((word, index) => {
			if (index === 0) return word.charAt(0).toUpperCase() + word.slice(1);
			return /^[A-Z][a-z]/.test(word) ? word : word.toLowerCase();
		})
		.join(' ');
}

function humanizeToolName(name: string): string {
	const words = name.replace(/[_-]+/g, ' ').trim().split(/\s+/).filter(Boolean);
	if (words.length === 0) return name;
	return words
		.map((word, index) => {
			if (index === 0) return word.charAt(0).toUpperCase() + word.slice(1);
			return word;
		})
		.join(' ');
}
