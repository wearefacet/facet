// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd
//
// Required French prose lookups for the Node reference generators. The
// Crystal generators use the same contract through fr_overlay.cr.

import { readFileSync } from 'node:fs';

export function loadOverlay(page, url) {
  const data = JSON.parse(readFileSync(url, 'utf8'));
  if (!data || Array.isArray(data) || typeof data !== 'object') {
    throw new Error(`gen_docs/fr_overlay: ${page}.json is not an object`);
  }

  const valueFor = (key) => {
    const value = data[key];
    return typeof value === 'string' && value.trim().length > 0 ? value : null;
  };

  return {
    get(key) {
      const value = valueFor(key);
      if (value === null) {
        throw new Error(`gen_docs/fr_overlay: missing or empty French overlay entry: ${page}.json:${key}`);
      }
      return value;
    },
    validate(keys) {
      const missing = [...new Set(keys)].filter((key) => valueFor(key) === null);
      if (missing.length > 0) {
        throw new Error(`gen_docs/fr_overlay: missing or empty French overlay entries for ${page}.json: ${missing.join(', ')}`);
      }
    },
  };
}
