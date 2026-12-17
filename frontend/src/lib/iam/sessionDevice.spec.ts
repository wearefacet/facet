// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, expect, it } from 'vitest';
import { parseSessionDevice } from './sessionDevice';

describe('parseSessionDevice', () => {
	it('returns null for a missing or empty header', () => {
		expect(parseSessionDevice(null)).toBeNull();
		expect(parseSessionDevice(undefined)).toBeNull();
		expect(parseSessionDevice('')).toBeNull();
		expect(parseSessionDevice('   ')).toBeNull();
	});

	it('identifies desktop browsers by operating system', () => {
		expect(
			parseSessionDevice(
				'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36'
			)
		).toEqual({ kind: 'desktop', os: 'macOS', model: null });
		expect(parseSessionDevice('Mozilla/5.0 (Windows NT 10.0; Win64; x64) Firefox/128.0')).toEqual({
			kind: 'desktop',
			os: 'Windows',
			model: null
		});
		expect(
			parseSessionDevice('Mozilla/5.0 (X11; Linux x86_64; rv:128.0) Gecko/20100101 Firefox/128.0')
		).toEqual({
			kind: 'desktop',
			os: 'Linux',
			model: null
		});
		expect(
			parseSessionDevice('Mozilla/5.0 (X11; CrOS x86_64 14541.0.0) Chrome/126.0.0.0 Safari/537.36')
		).toEqual({
			kind: 'desktop',
			os: 'ChromeOS',
			model: null
		});
		expect(
			parseSessionDevice('Mozilla/5.0 (X11; FreeBSD amd64; rv:128.0) Gecko/20100101 Firefox/128.0')
		).toEqual({
			kind: 'desktop',
			os: 'FreeBSD',
			model: null
		});
	});

	it('identifies iPhone, iPad and iPod as iOS devices', () => {
		expect(
			parseSessionDevice(
				'Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1'
			)
		).toEqual({ kind: 'mobile', os: 'iOS', model: 'iPhone' });
		expect(
			parseSessionDevice(
				'Mozilla/5.0 (iPad; CPU OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1'
			)
		).toEqual({ kind: 'tablet', os: 'iPadOS', model: 'iPad' });
		expect(
			parseSessionDevice('Mozilla/5.0 (iPod touch; CPU iPhone OS 15_0 like Mac OS X) Mobile/15E148')
		).toEqual({
			kind: 'mobile',
			os: 'iOS',
			model: 'iPod'
		});
	});

	it('identifies Android phones and their brands', () => {
		expect(
			parseSessionDevice(
				'Mozilla/5.0 (Linux; Android 14; SM-S918B) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36'
			)
		).toEqual({ kind: 'mobile', os: 'Android', model: 'Samsung' });
		expect(
			parseSessionDevice(
				'Mozilla/5.0 (Linux; Android 14; SM-S918B) AppleWebKit/537.36 (KHTML, like Gecko) SamsungBrowser/25.0 Chrome/121.0.0.0 Mobile Safari/537.36'
			)
		).toEqual({ kind: 'mobile', os: 'Android', model: 'Samsung' });
		expect(
			parseSessionDevice(
				'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36'
			)
		).toEqual({ kind: 'mobile', os: 'Android', model: 'Google Pixel' });
		expect(
			parseSessionDevice(
				'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) SamsungBrowser/25.0 Chrome/121.0.0.0 Mobile Safari/537.36'
			)
		).toEqual({ kind: 'mobile', os: 'Android', model: 'Google Pixel' });
		expect(
			parseSessionDevice(
				'Mozilla/5.0 (Linux; Android 13; Redmi Note 12) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36'
			)
		).toEqual({ kind: 'mobile', os: 'Android', model: 'Xiaomi' });
		expect(
			parseSessionDevice(
				'Mozilla/5.0 (Linux; Android 12; ONEPLUS A6013) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36'
			)
		).toEqual({ kind: 'mobile', os: 'Android', model: 'OnePlus' });
	});

	it('leaves the model unknown when the Android UA does not name a brand', () => {
		expect(
			parseSessionDevice(
				'Mozilla/5.0 (Linux; Android 14; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36'
			)
		).toEqual({ kind: 'mobile', os: 'Android', model: null });
	});

	it('identifies Android tablets when the UA omits the Mobile token', () => {
		expect(
			parseSessionDevice(
				'Mozilla/5.0 (Linux; Android 13; SM-X710) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36'
			)
		).toEqual({ kind: 'tablet', os: 'Android', model: 'Samsung' });
	});

	it('returns null for non-browser user agents', () => {
		expect(parseSessionDevice('curl/8.23.0')).toBeNull();
		expect(parseSessionDevice('facet-cli/1.0')).toBeNull();
	});
});
