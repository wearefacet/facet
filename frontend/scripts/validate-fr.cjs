// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * French catalogue parity validator — the scriptable half of the i18n review
 * bar (`doc/frontend/workflow.md` → Internationalization).
 *
 * `fr.json` must mirror `en.json` key-for-key, in the same order, with the
 * source's `{param}` placeholders intact and the French typography rules
 * applied: straight apostrophes, U+00A0 (NBSP) before `: ; ? !` and inside
 * « » guillemets, and the source's `…` `—` `·` characters preserved.
 *
 * Run via `pnpm check:i18n` (part of `pnpm lint`, so CI's frontend-fast job
 * catches drift). Exits non-zero and prints the offending keys on any rule
 * violation.
 */

'use strict';

const fs = require('node:fs');
const path = require('node:path');

const MESSAGES_DIR = path.join(__dirname, '..', 'messages');

function readLocale(name) {
	return JSON.parse(fs.readFileSync(path.join(MESSAGES_DIR, `${name}.json`), 'utf8'));
}

/** Sorted `{param}` set of one message — the multiset the two locales share. */
function paramsOf(value) {
	return (String(value).match(/\{[^}]+\}/g) ?? []).sort().join(',');
}

const failures = [];

function report(rule, keys) {
	if (keys.length === 0) return;
	failures.push(`${rule}:\n  ${keys.join('\n  ')}`);
}

const en = readLocale('en');
const fr = readLocale('fr');
const enKeys = Object.keys(en);
const frKeys = Object.keys(fr);

// Key-for-key, same order — a diff shows what moved.
report(
	'keys missing in fr.json',
	enKeys.filter((k) => !(k in fr))
);
report(
	'keys missing in en.json',
	frKeys.filter((k) => !(k in en))
);
report(
	'key order differs (fr.json must mirror en.json key-for-key, in order)',
	enKeys.filter((k, i) => frKeys[i] !== k)
);

// Placeholders survive translation.
report(
	'placeholder mismatch',
	enKeys.filter((k) => k in fr && paramsOf(en[k]) !== paramsOf(fr[k]))
);

// French typography: straight apostrophes.
report(
	'curly apostrophe (use the straight \u0027)',
	frKeys.filter((k) => typeof fr[k] === 'string' && fr[k].includes('\u2019'))
);

// French typography: NBSP before : ; ? ! (a plain space never precedes them).
report(
	'plain space before : ; ? ! (use U+00A0)',
	frKeys.filter((k) => typeof fr[k] === 'string' && /[ ][;:?!]/.test(fr[k]))
);

// French typography: NBSP inside « » guillemets.
report(
	'plain space inside « » (use U+00A0)',
	frKeys.filter((k) => typeof fr[k] === 'string' && /« | »/.test(fr[k]))
);

// The source's characters survive translation.
const PRESERVED = ['\u2026', '\u2014', '\u00b7'];
report(
	`fr drops a source character (${PRESERVED.map((c) => `U+${c.codePointAt(0).toString(16)}`).join(', ')})`,
	enKeys.filter((k) => k in fr && PRESERVED.some((c) => en[k].includes(c) && !fr[k].includes(c)))
);

if (failures.length > 0) {
	console.error(
		`fr.json parity check failed (${enKeys.length} en keys, ${frKeys.length} fr keys):\n`
	);
	for (const failure of failures) console.error(`- ${failure}\n`);
	process.exit(1);
}
console.log(`fr.json parity OK (${enKeys.length} keys)`);
