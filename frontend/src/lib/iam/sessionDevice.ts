// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

// Turns a session's raw User-Agent into a short, user-facing device
// descriptor for the Active sessions list. The backend stores the header
// verbatim; the display layer names the kind of device, the operating
// system, and — when the UA carries a recognisable Android model — the
// hardware brand. The raw string stays available as the row's tooltip.

export type SessionDeviceKind = 'desktop' | 'mobile' | 'tablet';

export interface SessionDevice {
	kind: SessionDeviceKind;
	/** Operating system family, e.g. "Linux", "macOS", "Android". */
	os: string;
	/** Device brand when recognised, e.g. "Samsung", "Google Pixel". */
	model: string | null;
}

/** Best-effort Android brand from the model token in the UA. */
function androidModel(ua: string): string | null {
	const token = /Android[^;]*;\s*([^;)]+)/i.exec(ua)?.[1]?.trim() ?? '';
	const haystack = token ? `${token} ${ua}` : ua;
	if (/\bSM-[A-Z]\d|\bSAMSUNG\b|\bSamsungBrowser\b/i.test(haystack)) return 'Samsung';
	if (/\bPixel\b/i.test(haystack)) return 'Google Pixel';
	if (/\bRedmi\b|\bXiaomi\b|\bMi\s+\w/i.test(haystack)) return 'Xiaomi';
	if (/\bOnePlus\b/i.test(haystack)) return 'OnePlus';
	if (/\bHUAWEI\b|\bHuawei\b/i.test(haystack)) return 'Huawei';
	if (/\bmoto\b|\bMotorola\b/i.test(haystack)) return 'Motorola';
	if (/\bOPPO\b|\bCPH\d/i.test(haystack)) return 'OPPO';
	if (/\bvivo\b/i.test(haystack)) return 'vivo';
	if (/\bSony\b|\bSO-\d|\bXQ-/i.test(haystack)) return 'Sony';
	if (/\bNokia\b/i.test(haystack)) return 'Nokia';
	return null;
}

/**
 * Parses a User-Agent into a device descriptor, or `null` when the header
 * is missing or does not identify a recognisable device.
 */
export function parseSessionDevice(userAgent: string | null | undefined): SessionDevice | null {
	const ua = userAgent?.trim();
	if (!ua) return null;

	if (/\biPad\b/i.test(ua)) return { kind: 'tablet', os: 'iPadOS', model: 'iPad' };
	if (/\biPod\b/i.test(ua)) return { kind: 'mobile', os: 'iOS', model: 'iPod' };
	if (/\biPhone\b/i.test(ua)) return { kind: 'mobile', os: 'iOS', model: 'iPhone' };

	if (/\bAndroid\b/i.test(ua)) {
		const tablet = !/\bMobile\b/i.test(ua) || /\bTablet\b/i.test(ua);
		return { kind: tablet ? 'tablet' : 'mobile', os: 'Android', model: androidModel(ua) };
	}

	if (/\bCrOS\b/i.test(ua)) return { kind: 'desktop', os: 'ChromeOS', model: null };
	if (/\bWindows Phone\b/i.test(ua)) return { kind: 'mobile', os: 'Windows Phone', model: null };
	if (/\bWindows\b/i.test(ua)) return { kind: 'desktop', os: 'Windows', model: null };
	if (/\bMacintosh\b|\bMac OS X\b/i.test(ua)) return { kind: 'desktop', os: 'macOS', model: null };
	if (/\bLinux\b/i.test(ua)) return { kind: 'desktop', os: 'Linux', model: null };
	if (/\bFreeBSD\b/i.test(ua)) return { kind: 'desktop', os: 'FreeBSD', model: null };

	return null;
}
