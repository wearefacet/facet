#!/usr/bin/env node
// Guards the diagram pipeline.
//
// Fails the build when:
//   - a page still carries a mermaid fence, or a D2 fence the renderer has
//     not converted yet — both would reach readers as a raw code block;
//   - a page hand-references a /diagrams/<hash> SVG that no D2 fence on any
//     page renders (an orphaned <img> pair ships as a broken image, while
//     the page itself still answers 200).
//
// scripts/build-diagrams.mjs turns every fence into two SVG files at build
// time and prints a fences-vs-rendered tally; this check turns the mismatch
// into a build failure.

import { createHash } from 'node:crypto';
import { readdirSync, readFileSync } from 'node:fs';
import { join, relative, sep } from 'node:path';
import { fileURLToPath } from 'node:url';

const SITE_ROOT = fileURLToPath(new URL('..', import.meta.url));
const DOCS_DIR = join(SITE_ROOT, 'src', 'content', 'docs');

const FENCE = /^```(mermaid|d2)\s*$/;
const IMG_REF = /\/diagrams\/([0-9a-f]{8})-(light|dark)\.svg/g;

function collectPages(dir, base = dir) {
	const pages = [];
	for (const entry of readdirSync(dir, { withFileTypes: true })) {
		const full = join(dir, entry.name);
		if (entry.isDirectory()) {
			pages.push(...collectPages(full, base));
		} else if (entry.name.endsWith('.md') || entry.name.endsWith('.mdx')) {
			pages.push(relative(base, full).split(sep).join('/'));
		}
	}
	return pages.sort();
}

const problems = [];
// Diagram ids already embedded on a page in rendered form: the HTML comment on
// `.md` pages, the JSX comment on `.mdx` pages (see build-diagrams.mjs). Each
// comment is followed by the <img> pair it produced.
const EMBEDDED_MD = /<!-- d2\n([\s\S]*?)\n-->/g;
const EMBEDDED_MDX = /\{\/\* d2\n([\s\S]*?)\n\*\/\}/g;
const rendered = new Set(); // 8-char hashes the fences and embedded blocks produce
for (const page of collectPages(DOCS_DIR)) {
	const text = readFileSync(join(DOCS_DIR, page), 'utf8');
	text.split('\n').forEach((line, index) => {
		const match = line.match(FENCE);
		if (!match) return;
		const hint = match[1] === 'mermaid' ? 'convert it to D2' : 'run "npm run diagrams"';
		problems.push(`${page}:${index + 1}: ${match[1]} fence — ${hint}.`);
	});
	const fences = [...text.matchAll(/```d2\n([\s\S]*?)```/g)];
	for (const fence of fences) {
		rendered.add(createHash('sha256').update(fence[1]).digest('hex').slice(0, 8));
	}
	for (const re of [EMBEDDED_MD, EMBEDDED_MDX]) {
		for (const block of text.matchAll(re)) {
			rendered.add(createHash('sha256').update(block[1]).digest('hex').slice(0, 8));
		}
	}
	for (const ref of text.matchAll(IMG_REF)) {
		if (!rendered.has(ref[1])) {
			problems.push(
				`${page}: /diagrams/${ref[1]}-*.svg referenced but no D2 source renders that id — restore the matching diagram source or delete the <img> pair.`,
			);
		}
	}
}

if (problems.length > 0) {
	console.error('check-diagrams: diagram sources are out of date.');
	for (const problem of problems) console.error(`  ${problem}`);
	process.exit(1);
}

console.log('check-diagrams: every diagram is a built SVG.');
