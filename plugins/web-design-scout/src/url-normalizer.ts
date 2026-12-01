import { ScoutError } from './errors.js';

const TRACKING_PARAMETERS = new Set([
  'fbclid', 'gclid', 'mc_cid', 'mc_eid', 'ref', 'referrer',
  'utm_campaign', 'utm_content', 'utm_medium', 'utm_source', 'utm_term'
]);

export function normalizeSourceUrl(raw: string): { url: string; normalizedUrl: string } {
  if (typeof raw !== 'string' || raw.trim().length === 0 || raw.length > 2048) {
    throw new ScoutError('INVALID_ARGUMENT', 'url must be between 1 and 2048 characters.', { field: 'url' });
  }
  let value: URL;
  try { value = new URL(raw.trim()); }
  catch { throw new ScoutError('INVALID_ARGUMENT', 'url must be a valid HTTP or HTTPS URL.', { field: 'url' }); }
  if (!['http:', 'https:'].includes(value.protocol) || value.username || value.password) {
    throw new ScoutError('INVALID_ARGUMENT', 'url must be an HTTP or HTTPS URL without embedded credentials.', { field: 'url' });
  }
  value.hash = '';
  for (const key of [...value.searchParams.keys()]) {
    if (TRACKING_PARAMETERS.has(key.toLowerCase()) || key.toLowerCase().startsWith('utm_')) {
      value.searchParams.delete(key);
    }
  }
  value.searchParams.sort();
  value.hostname = value.hostname.toLowerCase();
  if ((value.protocol === 'https:' && value.port === '443') || (value.protocol === 'http:' && value.port === '80')) {
    value.port = '';
  }
  if (value.pathname !== '/') value.pathname = value.pathname.replace(/\/+$/, '') || '/';
  const normalizedUrl = value.toString();
  return { url: normalizedUrl, normalizedUrl };
}
