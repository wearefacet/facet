// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, expect, it } from 'vitest';
import { renderMarkdown } from '../../src/markdown/markdown-renderer.js';

function html(md: string): string {
	return renderMarkdown(md)
		.map((seg) => (seg.kind === 'html' ? seg.html : ''))
		.join('');
}

describe('renderMarkdown — link URL schemes', () => {
	it('keeps http, https, and mailto links as anchors', () => {
		const out = html(
			'[https](https://example.com/page) [http](http://example.com/page) [email](mailto:team@example.com)'
		);
		expect(out).toContain('<a href="https://example.com/page"');
		expect(out).toContain('<a href="http://example.com/page"');
		expect(out).toContain('<a href="mailto:team@example.com"');
	});

	it('keeps relative and fragment links as anchors', () => {
		const out = html('[relative](/docs/page) [anchor](#section)');
		expect(out).toContain('<a href="/docs/page"');
		expect(out).toContain('<a href="#section"');
	});

	it.each([
		['javascript', '[js](javascript:alert(1))', 'js'],
		['uppercase javascript', '[js](JAVASCRIPT:alert(2))', 'js'],
		['data', '[data](data:text/html,<script>alert(1)</script>)', 'data'],
		['vbscript', '[vb](vbscript:msgbox(1))', 'vb'],
		['file', '[file](file:///etc/passwd)', 'file'],
		['unknown scheme', '[custom](custom-scheme:something)', 'custom']
	])('rejects a %s link scheme', (_name, md, text) => {
		const out = html(md);
		expect(out).not.toContain('<a');
		expect(out).not.toContain('href=');
		expect(out).toContain(text);
	});
});

describe('renderMarkdown — image URL schemes', () => {
	it('keeps http and https image sources', () => {
		const out = html(
			'![secure](https://example.com/logo.png) ![plain](http://example.com/logo.png)'
		);
		expect(out).toContain('<img src="https://example.com/logo.png"');
		expect(out).toContain('<img src="http://example.com/logo.png"');
	});

	it.each([
		['javascript', '![tracker](javascript:alert(1))', 'tracker'],
		['data', '![data](data:image/png;base64,iVBORw0KGgo=)', 'data'],
		['vbscript', '![vb](vbscript:msgbox(1))', 'vb'],
		['relative', '![relative](/logo.png)', 'relative'],
		['fragment', '![fragment](#logo)', 'fragment'],
		['mailto', '![mail](mailto:team@example.com)', 'mail']
	])('rejects a %s image source', (_name, md, alt) => {
		const out = html(md);
		expect(out).not.toContain('<img');
		expect(out).not.toContain('src=');
		expect(out).toContain(alt);
	});
});
