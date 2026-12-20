// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, it, expect } from 'vitest';
import { buildLoginRedirect, isSafeReturnTarget, safeRedirectTarget } from './loginRedirect.js';

describe('buildLoginRedirect', () => {
	it('keeps an app path as the return target', () => {
		expect(buildLoginRedirect('/hr/Employee')).toBe('/Login?redirectTo=%2Fhr%2FEmployee');
	});

	it('keeps the path and the query string', () => {
		const url = buildLoginRedirect('/_abc123/MachineType?page=2');
		expect(url.startsWith('/Login?redirectTo=')).toBe(true);
		expect(decodeURIComponent(url)).toBe('/Login?redirectTo=/_abc123/MachineType?page=2');
	});

	it('falls back to / for an empty path', () => {
		expect(buildLoginRedirect('')).toBe('/Login?redirectTo=%2F');
	});

	it('falls back to / for a target that is not root-relative', () => {
		expect(buildLoginRedirect('https://evil.example')).toBe('/Login?redirectTo=%2F');
	});

	it('falls back to / for a protocol-relative target', () => {
		expect(buildLoginRedirect('//evil.example')).toBe('/Login?redirectTo=%2F');
	});

	it('falls back to / for a backslash target', () => {
		expect(buildLoginRedirect('/\\evil.example')).toBe('/Login?redirectTo=%2F');
	});

	it('falls back to / for a target with a control character', () => {
		expect(buildLoginRedirect('/\tevil.example')).toBe('/Login?redirectTo=%2F');
	});

	it('falls back to / when the target is the login page itself', () => {
		expect(buildLoginRedirect('/Login')).toBe('/Login?redirectTo=%2F');
		expect(buildLoginRedirect('/Login?redirectTo=/x')).toBe('/Login?redirectTo=%2F');
	});
});

describe('isSafeReturnTarget', () => {
	it('accepts a root-relative path with a query string', () => {
		expect(isSafeReturnTarget('/OAuth/authorize?response_type=code&client_id=abc')).toBe(true);
	});

	it('accepts the workspace root', () => {
		expect(isSafeReturnTarget('/')).toBe(true);
	});

	it('refuses a path that is not root-relative', () => {
		expect(isSafeReturnTarget('https://evil.example')).toBe(false);
		expect(isSafeReturnTarget('')).toBe(false);
	});

	it('accepts root-relative same-origin paths', () => {
		expect(isSafeReturnTarget('/hr/Employee/42?tab=notes#top')).toBe(true);
	});

	it('refuses a protocol-relative target', () => {
		expect(isSafeReturnTarget('//evil.example')).toBe(false);
	});

	it('refuses any backslash target', () => {
		expect(isSafeReturnTarget('/\\evil.example')).toBe(false);
		expect(isSafeReturnTarget('/foo\\bar')).toBe(false);
	});

	it('refuses targets with control characters', () => {
		expect(isSafeReturnTarget('/\tevil.example')).toBe(false);
		expect(isSafeReturnTarget('/\r\nevil.example')).toBe(false);
		expect(isSafeReturnTarget('/foo\u0000bar')).toBe(false);
		expect(isSafeReturnTarget('/foo\u007fbar')).toBe(false);
		expect(isSafeReturnTarget('/foo\u0085bar')).toBe(false);
	});

	it('refuses an off-site absolute target', () => {
		expect(isSafeReturnTarget('https://evil.example/path')).toBe(false);
		expect(isSafeReturnTarget('http://evil.example/path')).toBe(false);
	});

	it('refuses the login page itself', () => {
		expect(isSafeReturnTarget('/Login')).toBe(false);
		expect(isSafeReturnTarget('/Login?redirectTo=/x')).toBe(false);
	});
});

describe('safeRedirectTarget', () => {
	it('answers the embedded target for a safe redirect', () => {
		// The shape the backend's login bounce builds (`/OAuth/authorize?…`).
		const params = new URLSearchParams(
			`redirectTo=${encodeURIComponent('/OAuth/authorize?response_type=code&client_id=abc')}`
		);
		expect(safeRedirectTarget(params)).toBe('/OAuth/authorize?response_type=code&client_id=abc');
	});

	it('answers / when the param is absent', () => {
		expect(safeRedirectTarget(new URLSearchParams())).toBe('/');
	});

	it('answers / when the param is empty', () => {
		expect(safeRedirectTarget(new URLSearchParams('redirectTo='))).toBe('/');
	});

	it('answers / for a target that fails the safety guard', () => {
		expect(safeRedirectTarget(new URLSearchParams('redirectTo=//evil.example'))).toBe('/');
		expect(safeRedirectTarget(new URLSearchParams('redirectTo=https://evil.example'))).toBe('/');
		expect(safeRedirectTarget(new URLSearchParams('redirectTo=%2FLogin'))).toBe('/');
		expect(safeRedirectTarget(new URLSearchParams('redirectTo=%2F%5Cevil.example'))).toBe('/');
	});
});
