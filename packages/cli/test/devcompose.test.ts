// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, expect, it } from 'vitest';
import {
	composeProjectName,
	instanceUrl,
	parseStackMarker,
	renderCaddyfile,
	renderCompose,
	renderDevConfig,
	renderEnv,
	renderFacetConfig,
	renderGitignore,
	renderStackMarker,
	type DevStackInput
} from '../src/devcompose.js';

const base: DevStackInput = {
	hostname: 'facet.localhost',
	port: 3443,
	version: 'latest',
	postgresPassword: 'pg-secret',
	jwtSigningKey: '-----BEGIN EC PRIVATE KEY-----\nMHc\n-----END EC PRIVATE KEY-----',
	projectName: 'facet-dev-demo-abc123'
};

describe('devcompose', () => {
	it('builds the instance URL', () => {
		expect(instanceUrl({ hostname: 'facet.localhost', port: 3443 })).toBe(
			'https://facet.localhost:3443'
		);
	});

	describe('compose', () => {
		it('uses the GHCR images and dev mode, never a build', () => {
			const compose = renderCompose(base);
			expect(compose).toContain('image: ghcr.io/wearefacet/facet:${FACET_VERSION:-latest}');
			expect(compose).toContain(
				'image: ghcr.io/wearefacet/facet-frontend:${FACET_VERSION:-latest}'
			);
			expect(compose).toContain('APP_ENV: dev');
			expect(compose).toContain('FACET_CONFIG_FILE: /app/config.dev.yml');
			expect(compose).not.toContain('build:');
		});

		it('mounts the dev config and no watch folder by default', () => {
			const compose = renderCompose(base);
			expect(compose).toContain('./config.dev.yml:/app/config.dev.yml:ro');
			expect(compose).not.toContain('./domains:/watch');
		});

		it('mounts the watch folder when watching', () => {
			const compose = renderCompose({ ...base, watchFolder: 'domains' });
			expect(compose).toContain('./domains:/watch:ro');
		});
	});

	describe('env', () => {
		it('embeds a URL-safe password that parses as the DATABASE_URL userinfo', () => {
			const env = renderEnv(base);
			const password = /^POSTGRES_PASSWORD=(.*)$/m.exec(env)?.[1] ?? '';
			const url = new URL(`postgres://facet:${password}@postgres:5432/facet`);
			expect(url.password).toBe(password);
			expect(url.hostname).toBe('postgres');
		});

		it('carries the generated secrets and settings', () => {
			const env = renderEnv(base);
			expect(env).toContain('POSTGRES_PASSWORD=pg-secret');
			expect(env).toContain('FACET_HOSTNAME=facet.localhost');
			expect(env).toContain('HTTPS_PORT=3443');
			expect(env).toContain('JWT_SIGNING_KEY="-----BEGIN EC PRIVATE KEY-----\\nMHc');
		});
	});

	describe('dev config', () => {
		it('carries every loader-required section', () => {
			const config = renderDevConfig(base);
			for (const key of [
				'host:',
				'base_url:',
				'artifact_base_url:',
				'artifact_grant_secret:',
				'artifact:',
				'storage:',
				'event:',
				'secrets:',
				'master_key:'
			]) {
				expect(config).toContain(key);
			}
		});

		it('points at the container services, not localhost', () => {
			const config = renderDevConfig(base);
			expect(config).toContain('url: "redis://redis:6379/0"');
			expect(config).not.toContain('localhost:6379');
			expect(config).toContain('directory: /data/store');
		});

		it('uses dev-only values: stdout mail and non-secure cookies', () => {
			const config = renderDevConfig(base);
			expect(config).toContain('adapter: dev');
			expect(config).toContain('secure_cookies: false');
		});

		it('omits the watcher section by default', () => {
			expect(renderDevConfig(base)).not.toContain('domain_watch');
		});

		it('writes the watcher at the container path when watching', () => {
			const config = renderDevConfig({ ...base, watchFolder: 'domains' });
			expect(config).toContain('domain_watch:');
			expect(config).toContain('path: /watch');
		});
	});

	it('renders a caddyfile with the backend and frontend routes', () => {
		const caddy = renderCaddyfile();
		expect(caddy).toContain('/Api/*');
		expect(caddy).toContain('reverse_proxy');
	});

	it('writes a facet config with targets only — no deploy app', () => {
		const parsed = JSON.parse(renderFacetConfig(base)) as Record<string, unknown>;
		expect(parsed).toEqual({
			targets: { dev: { url: 'https://facet.localhost:3443' } },
			defaultTarget: 'dev'
		});
		expect(parsed['app']).toBeUndefined();
	});

	it('gitignores the env and local key files', () => {
		const ignore = renderGitignore('domains');
		expect(ignore).toContain('.env');
		expect(ignore).toContain('.facet.local.json');
		expect(ignore).toContain('.facet-stack.json');
		expect(ignore).toContain('domains/');
	});

	it('ignores only the watched folder that exists', () => {
		expect(renderGitignore()).not.toContain('domains/');
		expect(renderGitignore('my-doctypes')).toContain('my-doctypes/');
	});

	describe('compose project name', () => {
		it('is readable and lower-case', () => {
			const name = composeProjectName('/home/me/My Facet Stack');
			expect(name).toMatch(/^[a-z0-9_-]+$/);
			expect(name.startsWith('facet-dev-my-facet-stack-')).toBe(true);
		});

		it('differs for two folders with the same basename', () => {
			expect(composeProjectName('/a/superfacet')).not.toBe(composeProjectName('/b/superfacet'));
		});

		it('is stable for the same folder', () => {
			expect(composeProjectName('/a/superfacet')).toBe(composeProjectName('/a/superfacet'));
		});

		it('falls back to a readable slug for an unusable folder name', () => {
			expect(composeProjectName('/a/+++')).toMatch(/^facet-dev-stack-[0-9a-f]{6}$/);
		});

		it('rides in .env and the compose name field', () => {
			expect(renderEnv(base)).toContain('COMPOSE_PROJECT_NAME=facet-dev-demo-abc123');
			expect(renderCompose(base)).toContain('name: ${COMPOSE_PROJECT_NAME:-facet-dev}');
		});
	});

	describe('stack marker', () => {
		it('round-trips the seed state', () => {
			const marker = {
				projectName: 'facet-dev-demo-abc123',
				seededAt: '2026-11-29T03:17:00.000Z',
				watchFolder: 'domains'
			};
			expect(parseStackMarker(renderStackMarker(marker))).toEqual(marker);
		});

		it('reads a never-seeded marker', () => {
			expect(parseStackMarker(renderStackMarker({ projectName: 'x' }))).toEqual({
				projectName: 'x'
			});
		});

		it('returns undefined for malformed content', () => {
			expect(parseStackMarker('not json')).toBeUndefined();
			expect(parseStackMarker('null')).toBeUndefined();
			expect(parseStackMarker('{"seededAt":"x"}')).toBeUndefined();
		});
	});
});
