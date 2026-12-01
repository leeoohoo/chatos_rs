import { ScoutError } from './errors.js';
import {
  DEFAULT_SETTINGS,
  SOURCE_AVAILABILITIES,
  SOURCE_KINDS,
  SOURCE_ORIGINS,
  SOURCE_USAGES,
  SOURCE_VISIBILITIES,
  type DesignScoutStoreV1,
  type DesignSource,
  type ScoutSettings,
  type SourceKind,
  type SourceAvailability,
  type SourceOrigin,
  type SourceUsage,
  type SourceVisibility
} from './types.js';
import { normalizeSourceUrl } from './url-normalizer.js';

export function objectValue(value: unknown, field = 'input'): Record<string, unknown> {
  if (!value || typeof value !== 'object' || Array.isArray(value)) {
    throw new ScoutError('INVALID_ARGUMENT', `${field} must be an object.`, { field });
  }
  return value as Record<string, unknown>;
}

export function rejectUnknown(value: Record<string, unknown>, allowed: readonly string[], field = 'input'): void {
  const unexpected = Object.keys(value).find((key) => !allowed.includes(key));
  if (unexpected) throw new ScoutError('INVALID_ARGUMENT', `${field} contains unknown field ${unexpected}.`, { field: unexpected });
}

export function stringValue(value: unknown, field: string, min: number, max: number): string {
  if (typeof value !== 'string') throw new ScoutError('INVALID_ARGUMENT', `${field} must be a string.`, { field });
  const normalized = value.trim();
  if (normalized.length < min || normalized.length > max) {
    throw new ScoutError('INVALID_ARGUMENT', `${field} must be between ${min} and ${max} characters.`, { field });
  }
  return normalized;
}

export function optionalString(value: unknown, field: string, max: number): string | undefined {
  if (value === undefined || value === null || value === '') return undefined;
  return stringValue(value, field, 1, max);
}

export function stringArray(value: unknown, field: string, maxItems: number, required = false): string[] {
  if (value === undefined && !required) return [];
  if (!Array.isArray(value) || (required && value.length === 0) || value.length > maxItems) {
    throw new ScoutError('INVALID_ARGUMENT', `${field} must contain ${required ? '1' : '0'} to ${maxItems} strings.`, { field });
  }
  const items = value.map((item, index) => stringValue(item, `${field}[${index}]`, 1, 64));
  return [...new Set(items.map((item) => item.toLowerCase()))];
}

function enumValue<T extends string>(value: unknown, field: string, allowed: readonly T[]): T {
  if (typeof value !== 'string' || !allowed.includes(value as T)) {
    throw new ScoutError('INVALID_ARGUMENT', `${field} is invalid.`, { field });
  }
  return value as T;
}

export function timestampValue(value: unknown, field: string, required = true): string | undefined {
  if (value === undefined && !required) return undefined;
  const text = stringValue(value, field, 1, 64);
  const milliseconds = Date.parse(text);
  if (!Number.isFinite(milliseconds)) throw new ScoutError('INVALID_ARGUMENT', `${field} must be an RFC 3339 timestamp.`, { field });
  return new Date(milliseconds).toISOString();
}

export function sourcePayload(value: unknown, origin: SourceOrigin, requireVerification: boolean): DesignSource {
  const item = objectValue(value, 'source');
  rejectUnknown(item, [
    'id', 'url', 'normalizedUrl', 'title', 'description', 'kind', 'tags', 'industries', 'languages',
    'visibility', 'availability', 'accessNote', 'usage', 'licenseNote', 'origin', 'enabled', 'createdAt', 'updatedAt', 'verifiedAt'
  ], 'source');
  const now = new Date().toISOString();
  const url = normalizeSourceUrl(stringValue(item.url, 'url', 1, 2048));
  return {
    id: optionalString(item.id, 'id', 160) ?? '',
    ...url,
    title: stringValue(item.title, 'title', 1, 200),
    ...(optionalString(item.description, 'description', 2000) ? { description: optionalString(item.description, 'description', 2000) } : {}),
    kind: enumValue<SourceKind>(item.kind, 'kind', SOURCE_KINDS),
    tags: stringArray(item.tags, 'tags', 20, true),
    industries: stringArray(item.industries, 'industries', 20),
    languages: stringArray(item.languages, 'languages', 10),
    visibility: enumValue<SourceVisibility>(item.visibility, 'visibility', SOURCE_VISIBILITIES),
    availability: item.availability === undefined
      ? (item.visibility === 'full' ? 'available' : item.visibility === 'unknown' ? 'unavailable' : 'limited')
      : enumValue<SourceAvailability>(item.availability, 'availability', SOURCE_AVAILABILITIES),
    ...(optionalString(item.accessNote, 'accessNote', 500) ? { accessNote: optionalString(item.accessNote, 'accessNote', 500) } : {}),
    usage: enumValue<SourceUsage>(item.usage, 'usage', SOURCE_USAGES),
    ...(optionalString(item.licenseNote, 'licenseNote', 1000) ? { licenseNote: optionalString(item.licenseNote, 'licenseNote', 1000) } : {}),
    origin,
    enabled: typeof item.enabled === 'boolean' ? item.enabled : true,
    createdAt: timestampValue(item.createdAt, 'createdAt', false) ?? now,
    updatedAt: timestampValue(item.updatedAt, 'updatedAt', false) ?? now,
    ...(timestampValue(item.verifiedAt, 'verifiedAt', requireVerification)
      ? { verifiedAt: timestampValue(item.verifiedAt, 'verifiedAt', requireVerification) }
      : {})
  };
}

export function createSourcePayload(value: unknown, origin: 'ai' | 'user', requireVerification: boolean): DesignSource {
  const item = objectValue(value, 'source');
  rejectUnknown(item, [
    'url', 'title', 'description', 'kind', 'tags', 'industries', 'languages',
    'visibility', 'availability', 'accessNote', 'usage', 'licenseNote', 'verifiedAt'
  ], 'source');
  return sourcePayload(item, origin, requireVerification);
}

export function settingsValue(value: unknown): ScoutSettings {
  const item = objectValue(value, 'settings');
  rejectUnknown(item, Object.keys(DEFAULT_SETTINGS), 'settings');
  const maxReferences = item.maxReferencesPerTask;
  if (!Number.isInteger(maxReferences) || (maxReferences as number) < 1 || (maxReferences as number) > 5) {
    throw new ScoutError('INVALID_ARGUMENT', 'maxReferencesPerTask must be an integer between 1 and 5.', { field: 'maxReferencesPerTask' });
  }
  for (const name of ['allowAiDiscovery', 'verifyDesktop', 'verifyMobile', 'allowRemoteAssets'] as const) {
    if (typeof item[name] !== 'boolean') throw new ScoutError('INVALID_ARGUMENT', `${name} must be boolean.`, { field: name });
  }
  if (!['auto', 'svg', 'static-site'].includes(String(item.defaultOutput))) {
    throw new ScoutError('INVALID_ARGUMENT', 'defaultOutput is invalid.', { field: 'defaultOutput' });
  }
  return {
    maxReferencesPerTask: maxReferences as number,
    allowAiDiscovery: item.allowAiDiscovery as boolean,
    verifyDesktop: item.verifyDesktop as boolean,
    verifyMobile: item.verifyMobile as boolean,
    defaultOutput: item.defaultOutput as ScoutSettings['defaultOutput'],
    allowRemoteAssets: item.allowRemoteAssets as boolean
  };
}

export function storeValue(value: unknown): DesignScoutStoreV1 {
  const item = objectValue(value, 'store');
  if (item.schemaVersion !== 1) {
    throw new ScoutError('UNSUPPORTED_STORE_VERSION', 'The source library uses an unsupported schema version.');
  }
  if (!Number.isSafeInteger(item.revision) || (item.revision as number) < 0) {
    throw new ScoutError('STORE_CORRUPT', 'The source library revision is invalid.');
  }
  if (!Array.isArray(item.customSources)) throw new ScoutError('STORE_CORRUPT', 'The source library is invalid.');
  const customSources = item.customSources.map((source) => {
    const raw = objectValue(source, 'source');
    const origin = enumValue<SourceOrigin>(raw.origin, 'origin', SOURCE_ORIGINS);
    if (origin === 'builtin') throw new ScoutError('STORE_CORRUPT', 'Custom sources cannot use builtin origin.');
    const parsed = sourcePayload(source, origin, false);
    parsed.id = stringValue(raw.id, 'id', 1, 160);
    return parsed;
  });
  const overrides = objectValue(item.sourceOverrides, 'sourceOverrides');
  const sourceOverrides: DesignScoutStoreV1['sourceOverrides'] = {};
  for (const [id, overrideValue] of Object.entries(overrides)) {
    const override = objectValue(overrideValue, `sourceOverrides.${id}`);
    const updatedAt = timestampValue(override.updatedAt, 'updatedAt')!;
    sourceOverrides[id] = {
      ...(typeof override.enabled === 'boolean' ? { enabled: override.enabled } : {}),
      ...(optionalString(override.description, 'description', 2000) ? { description: optionalString(override.description, 'description', 2000) } : {}),
      ...(override.tags !== undefined ? { tags: stringArray(override.tags, 'tags', 20) } : {}),
      ...(override.industries !== undefined ? { industries: stringArray(override.industries, 'industries', 20) } : {}),
      ...(override.languages !== undefined ? { languages: stringArray(override.languages, 'languages', 10) } : {}),
      ...(override.visibility !== undefined ? { visibility: enumValue(override.visibility, 'visibility', SOURCE_VISIBILITIES) } : {}),
      ...(override.availability !== undefined ? { availability: enumValue(override.availability, 'availability', SOURCE_AVAILABILITIES) } : {}),
      ...(optionalString(override.accessNote, 'accessNote', 500) ? { accessNote: optionalString(override.accessNote, 'accessNote', 500) } : {}),
      ...(override.usage !== undefined ? { usage: enumValue(override.usage, 'usage', SOURCE_USAGES) } : {}),
      ...(optionalString(override.licenseNote, 'licenseNote', 1000) ? { licenseNote: optionalString(override.licenseNote, 'licenseNote', 1000) } : {}),
      ...(timestampValue(override.verifiedAt, 'verifiedAt', false) ? { verifiedAt: timestampValue(override.verifiedAt, 'verifiedAt', false) } : {}),
      updatedAt
    };
  }
  return {
    schemaVersion: 1,
    revision: item.revision as number,
    updatedAt: timestampValue(item.updatedAt, 'updatedAt')!,
    customSources,
    sourceOverrides,
    settings: settingsValue(item.settings)
  };
}
