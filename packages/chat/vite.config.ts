// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { defineConfig } from 'vite';
import { svelte } from '@sveltejs/vite-plugin-svelte';

/**
 * The library build: one browser-ready ESM bundle (`dist/index.js`). Every
 * runtime dependency is bundled in, Svelte included, so a host with a plain
 * JavaScript build (no Svelte plugin) loads it as one file. `mermaid` stays
 * an optional external: it is a lazy dynamic import, and a host without it
 * falls back to plain code blocks (README → Mermaid diagrams).
 */
export default defineConfig({
	plugins: [svelte()],
	build: {
		lib: {
			entry: 'src/index.ts',
			formats: ['es'],
			fileName: () => 'index.js'
		},
		rollupOptions: {
			external: [/^mermaid($|\/)/]
		},
		sourcemap: true
	}
});
