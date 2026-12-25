// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Package-local confirmation dialog with one optional free-text input.
 *
 * The chat package ships no shared dialog primitive and mounts inside a
 * shadow root, so this module renders its own overlay into the nearest
 * shadow root (falling back to `document.body`) and resolves a promise when
 * the user answers. It mirrors the app's `$lib/confirm.svelte` contract:
 * callers `await confirmWithText({ title, message, prompt })` and read
 * `{ ok, text }`. A second call while one is pending settles the first as
 * cancelled — the dialog is a single, shared surface.
 */

export interface ConfirmPrompt {
	/** Field label above the input. */
	label?: string;
	/** Placeholder inside the input. */
	placeholder?: string;
}

export interface ConfirmOptions {
	title: string;
	message?: string;
	confirmLabel?: string;
	cancelLabel?: string;
	/** `danger` paints the confirm button with the danger colour. */
	variant?: 'default' | 'danger';
	/** When set, the dialog renders one optional free-text input. */
	prompt?: ConfirmPrompt;
}

export interface ConfirmTextResult {
	ok: boolean;
	/** The captured text — `''` when cancelled or left empty. */
	text: string;
}

/** The current pending request — read by {@link render}. */
let pending: ConfirmOptions | null = $state(null);
let resolver: ((value: boolean, text?: string) => void) | null = null;
let dialog: HTMLElement | null = null;
let onKeydown: ((e: KeyboardEvent) => void) | null = null;

/**
 * Open the confirmation dialog and resolve with the button answer plus the
 * captured prompt text (empty when the dialog carries no `prompt`, the input
 * was left empty, or the dialog was cancelled). On the server this resolves
 * `false` immediately (no DOM, no dialog).
 */
export function confirmWithText(options: ConfirmOptions): Promise<ConfirmTextResult> {
	if (typeof window === 'undefined') return Promise.resolve({ ok: false, text: '' });
	// A second request settles the first as cancelled — one shared surface.
	settle(false);
	pending = options;
	return new Promise<ConfirmTextResult>((resolve) => {
		resolver = (ok, text) => resolve({ ok, text: text ?? '' });
		render();
	});
}

/**
 * Settle the pending confirm (`true` = confirmed, `false` = dismissed).
 * `text` carries the captured prompt text; it is discarded when the dialog
 * was dismissed — a cancelled confirmation never leaks what was typed into it.
 */
function settle(value: boolean, text?: string): void {
	const resolve = resolver;
	resolver = null;
	pending = null;
	teardown();
	resolve?.(value, value ? text : undefined);
}

/** The nearest root the dialog should render into: the package's open shadow
 * root when one is reachable, otherwise the document body. */
function resolveRoot(): ParentNode {
	const active = document.activeElement;
	if (active?.shadowRoot) return active.shadowRoot;
	for (const tag of ['facet-assistant', 'facet-assistant-window']) {
		const host = document.querySelector(tag);
		if (host?.shadowRoot) return host.shadowRoot;
	}
	return document.body;
}

function render(): void {
	const opts = pending;
	if (!opts) return;

	const overlay = document.createElement('div');
	overlay.className = 'facet-confirm-overlay';
	overlay.setAttribute('style', OVERLAY_STYLE);

	const content = document.createElement('div');
	content.className = 'facet-confirm-content';
	content.setAttribute('style', CONTENT_STYLE);
	content.setAttribute('role', 'dialog');
	content.setAttribute('aria-modal', 'true');

	const title = document.createElement('h2');
	title.className = 'facet-confirm-title';
	title.setAttribute('style', TITLE_STYLE);
	title.textContent = opts.title;
	content.appendChild(title);

	if (opts.message) {
		const desc = document.createElement('p');
		desc.className = 'facet-confirm-desc';
		desc.setAttribute('style', DESC_STYLE);
		desc.textContent = opts.message;
		content.appendChild(desc);
	}

	let input: HTMLInputElement | null = null;
	if (opts.prompt) {
		const field = document.createElement('label');
		field.className = 'facet-confirm-field';
		field.setAttribute('style', FIELD_STYLE);
		if (opts.prompt.label) {
			const label = document.createElement('span');
			label.setAttribute('style', LABEL_STYLE);
			label.textContent = opts.prompt.label;
			field.appendChild(label);
		}
		input = document.createElement('input');
		input.type = 'text';
		input.className = 'facet-confirm-input';
		input.setAttribute('style', INPUT_STYLE);
		if (opts.prompt.placeholder) input.placeholder = opts.prompt.placeholder;
		input.addEventListener('keydown', (e) => {
			if (e.key === 'Enter') {
				e.preventDefault();
				settle(true, input?.value ?? '');
			}
		});
		field.appendChild(input);
		content.appendChild(field);
	}

	const actions = document.createElement('div');
	actions.className = 'facet-confirm-actions';
	actions.setAttribute('style', ACTIONS_STYLE);

	const cancel = document.createElement('button');
	cancel.type = 'button';
	cancel.className = 'facet-confirm-cancel';
	cancel.setAttribute('style', CANCEL_STYLE);
	cancel.textContent = opts.cancelLabel ?? 'Cancel';
	cancel.addEventListener('click', () => settle(false));

	const confirm = document.createElement('button');
	confirm.type = 'button';
	confirm.className = 'facet-confirm-confirm';
	confirm.setAttribute('style', opts.variant === 'danger' ? CONFIRM_DANGER_STYLE : CONFIRM_STYLE);
	confirm.textContent = opts.confirmLabel ?? 'Confirm';
	confirm.addEventListener('click', () => settle(true, input?.value ?? ''));

	actions.appendChild(cancel);
	actions.appendChild(confirm);
	content.appendChild(actions);

	overlay.appendChild(content);
	overlay.addEventListener('mousedown', (e) => {
		if (e.target === overlay) settle(false);
	});

	onKeydown = (e: KeyboardEvent) => {
		if (e.key === 'Escape') {
			e.preventDefault();
			settle(false);
		}
	};
	document.addEventListener('keydown', onKeydown, true);

	resolveRoot().appendChild(overlay);
	dialog = overlay;
	(input ?? confirm).focus();
}

function teardown(): void {
	if (onKeydown) {
		document.removeEventListener('keydown', onKeydown, true);
		onKeydown = null;
	}
	dialog?.remove();
	dialog = null;
}

// Inline styles: the dialog is built imperatively, so it carries no Svelte
// component scope. The `--facet-*` tokens inherit from the shadow root; the
// fallbacks keep it readable when it lands on `document.body` instead.
const OVERLAY_STYLE =
	'position:fixed;inset:0;background:rgba(0,0,0,0.45);z-index:120;display:flex;align-items:center;justify-content:center;';
const CONTENT_STYLE =
	'width:min(400px,90vw);display:flex;flex-direction:column;gap:10px;background:var(--facet-surface,#fff);border:1px solid var(--facet-border,#d0d0d0);border-radius:var(--facet-r-lg,10px);box-shadow:0 12px 40px rgba(0,0,0,0.25);padding:20px;color:var(--facet-text,#1a1a1a);font-family:inherit;';
const TITLE_STYLE =
	'font-family:var(--facet-font-display,inherit);font-size:15px;font-weight:600;margin:0;';
const DESC_STYLE = 'font-size:13px;color:var(--facet-text-2,#555);line-height:1.5;margin:0;';
const FIELD_STYLE = 'display:flex;flex-direction:column;gap:4px;';
const LABEL_STYLE = 'font-size:12px;font-weight:500;color:var(--facet-text-2,#555);';
const INPUT_STYLE =
	'width:100%;box-sizing:border-box;border:1px solid var(--facet-border-strong,var(--facet-border,#d0d0d0));border-radius:var(--facet-r-sm,6px);background:var(--facet-surface,#fff);color:var(--facet-text,#1a1a1a);font:inherit;font-size:13px;padding:7px 9px;outline:none;';
const ACTIONS_STYLE = 'display:flex;justify-content:flex-end;gap:8px;margin-top:8px;';
const CANCEL_STYLE =
	'border:1px solid var(--facet-border-strong,var(--facet-border,#d0d0d0));background:var(--facet-surface,#fff);color:var(--facet-text-2,#555);border-radius:var(--facet-r-sm,6px);padding:6px 12px;font-size:12.5px;font-weight:500;cursor:pointer;';
const CONFIRM_STYLE =
	'border:none;background:var(--facet-accent,#3b6ef5);color:var(--facet-on-accent,#fff);border-radius:var(--facet-r-sm,6px);padding:6px 12px;font-size:12.5px;font-weight:500;cursor:pointer;';
const CONFIRM_DANGER_STYLE =
	'border:none;background:var(--facet-danger,#c0392b);color:var(--facet-on-accent,#fff);border-radius:var(--facet-r-sm,6px);padding:6px 12px;font-size:12.5px;font-weight:500;cursor:pointer;';
