// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { copyFile } from 'node:fs/promises';
import path from 'node:path';

/**
 * Copies @facetapp/chat's built bundle into the miniapp fixture. The package's
 * vite lib build ships one browser-ready ESM with every dependency bundled in
 * (Svelte included), so a host with a plain JavaScript build loads it as one
 * file — this script places that file where the miniapp build copies it into
 * every deployed build. `mermaid` stays a lazy dynamic import: the fixture
 * does not install it, so fenced blocks fall back to plain code (chat package
 * README → Mermaid diagrams).
 *
 * Usage: node bundle-assistant.mjs <chat-package-root> <out-file>
 */

const [chatRoot, outfile] = process.argv.slice(2);
if (!chatRoot || !outfile) {
	console.error('usage: node bundle-assistant.mjs <chat-package-root> <out-file>');
	process.exit(2);
}

await copyFile(path.resolve(chatRoot, 'dist', 'index.js'), outfile);
