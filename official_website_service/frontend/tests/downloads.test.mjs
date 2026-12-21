import { test } from 'node:test';
import assert from 'node:assert/strict';
import { macDownloads } from '../src/downloads.ts';
const file = platform => ({ platform, download_url: '/api/site/downloads/' + platform });
const catalog = (...artifacts) => ({ available: true, release: { version: '3.1', artifacts } });
test('only published Mac builds are offered, once per CPU', () => {
  const intel = file('macos-x64');
  assert.deepEqual(macDownloads(catalog(intel, file('windows-x64'), intel, file('macos-arm64'))).map(x => x.label), ['Apple 芯片', 'Intel 芯片']);
  assert.equal(macDownloads(catalog(intel))[0].url, intel.download_url);
});
test('no invented packages or arbitrary links for empty, disabled or malformed catalogs', () => {
  for (const payload of [null, {}, catalog(), { ...catalog(file('macos-x64')), available: false },
    catalog({ ...file('macos-arm64'), download_url: 'https://example.com' }), catalog(null)])
    assert.deepEqual(macDownloads(payload), []);
});
