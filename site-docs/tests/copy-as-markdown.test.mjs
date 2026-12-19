import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import test from 'node:test';

const en = JSON.parse(
	await readFile(new URL('../../frontend/messages/en.json', import.meta.url), 'utf8')
);
const fr = JSON.parse(
	await readFile(new URL('../../frontend/messages/fr.json', import.meta.url), 'utf8')
);

let importSeq = 0;

async function setup(t, locale, clipboardSucceeds) {
	const catalog = locale === 'fr' ? fr : en;
	const listeners = new Map();
	const button = {
		dataset: {
			defaultLabel: catalog.common_copy_as_markdown,
			copiedLabel: catalog.common_copied,
			failedLabel: catalog.common_copy_failed
		},
		textContent: catalog.common_copy_as_markdown,
		hidden: false
	};
	let resetTimer;

	class FakeElement {
		closest(selector) {
			return selector === '#copy-as-markdown' ? button : null;
		}
	}

	const document = {
		readyState: 'loading',
		getElementById: (id) => (id === 'copy-as-markdown' ? button : null),
		addEventListener: (type, handler) => listeners.set(type, handler),
		createElement: () => ({ style: {}, select() {}, remove() {} }),
		body: { append() {} },
		execCommand: () => false
	};
	const window = {
		location: { pathname: locale === 'fr' ? '/fr/example/' : '/example/' },
		fetch: async (_url, options) =>
			options?.method === 'HEAD' ? { ok: true } : { ok: true, text: async () => '# Page' },
		setTimeout: (callback) => {
			resetTimer = callback;
			return 1;
		}
	};
	const navigator = {
		clipboard: {
			writeText: async () => {
				if (!clipboardSucceeds) throw new Error('Clipboard denied');
			}
		}
	};

	for (const [key, value] of Object.entries({
		document,
		window,
		navigator,
		Element: FakeElement,
		clearTimeout: () => {}
	})) {
		const descriptor = Object.getOwnPropertyDescriptor(globalThis, key);
		Object.defineProperty(globalThis, key, { value, configurable: true, writable: true });
		t.after(() => {
			if (descriptor) Object.defineProperty(globalThis, key, descriptor);
			else delete globalThis[key];
		});
	}

	await import(`../src/scripts/copy-as-markdown.ts?test=${++importSeq}`);

	return {
		button,
		catalog,
		async click() {
			listeners.get('click')({ target: new FakeElement() });
			await new Promise((resolve) => setImmediate(resolve));
			await new Promise((resolve) => setImmediate(resolve));
		},
		reset() {
			assert.equal(typeof resetTimer, 'function');
			resetTimer();
		}
	};
}

for (const locale of ['en', 'fr']) {
	test(`${locale}: copied feedback and reset use catalog labels`, async (t) => {
		const env = await setup(t, locale, true);
		assert.equal(env.button.textContent, env.catalog.common_copy_as_markdown);

		await env.click();
		assert.equal(env.button.textContent, env.catalog.common_copied);

		env.reset();
		assert.equal(env.button.textContent, env.catalog.common_copy_as_markdown);
	});

	test(`${locale}: failed feedback and reset use catalog labels`, async (t) => {
		const env = await setup(t, locale, false);
		assert.equal(env.button.textContent, env.catalog.common_copy_as_markdown);

		await env.click();
		assert.equal(env.button.textContent, env.catalog.common_copy_failed);

		env.reset();
		assert.equal(env.button.textContent, env.catalog.common_copy_as_markdown);
	});
}
