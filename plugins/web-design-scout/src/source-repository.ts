import { randomUUID } from 'node:crypto';
import { constants } from 'node:fs';
import { access, chmod, copyFile, mkdir, open, readFile, readdir, rename, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import lockfile from 'proper-lockfile';
import { ScoutError } from './errors.js';
import { createSourcePayload, objectValue, rejectUnknown, sourcePayload, storeValue, stringArray, stringValue, timestampValue } from './source-schema.js';
import { DEFAULT_SETTINGS, SOURCE_AVAILABILITIES, SOURCE_KINDS, SOURCE_ORIGINS, SOURCE_VISIBILITIES, type DesignScoutStoreV1, type DesignSource, type ScoutSettings, type SourceAvailability, type SourceKind, type SourceOrigin, type SourceView, type SourceVisibility } from './types.js';
import { normalizeSourceUrl } from './url-normalizer.js';

interface RepositoryOptions {
  dataRoot?: string;
  packageRoot?: string;
  now?: () => Date;
}

interface StoreRead {
  store: DesignScoutStoreV1;
  recoveredFromBackup: boolean;
}

export interface SearchInput {
  query?: string;
  sourceIds?: string[];
  kinds?: SourceKind[];
  tags?: string[];
  industries?: string[];
  origins?: SourceOrigin[];
  visibility?: SourceVisibility[];
  availability?: SourceAvailability[];
  enabledOnly?: boolean;
  limit?: number;
}

const OPTIONAL_TEXT_FIELDS = ['description', 'accessNote', 'licenseNote'] as const;
const BUILTIN_READ_ONLY_FIELDS = new Set(['title', 'url', 'kind']);

function defaultStore(now: string): DesignScoutStoreV1 {
  return {
    schemaVersion: 1,
    revision: 0,
    updatedAt: now,
    customSources: [],
    sourceOverrides: {},
    settings: structuredClone(DEFAULT_SETTINGS)
  };
}

function sourceView(source: DesignSource): SourceView {
  const { normalizedUrl: _normalizedUrl, ...view } = source;
  return view;
}

function domainFor(url: string): string {
  try { return new URL(url).hostname.replace(/^www\./, ''); }
  catch { return ''; }
}

function containsQueryToken(value: string, token: string): boolean {
  const words = value.toLowerCase().match(/[\p{L}\p{N}]+/gu) ?? [];
  return words.some((word) => word === token || (token.length >= 3 && word.includes(token)));
}

function isStale(source: DesignSource, now: Date): boolean {
  if (source.origin === 'builtin') return false;
  if (!source.verifiedAt) return true;
  return now.getTime() - Date.parse(source.verifiedAt) > 90 * 24 * 60 * 60 * 1000;
}

function nextTimestamp(now: Date, previous: string): string {
  return new Date(Math.max(now.getTime(), Date.parse(previous) + 1)).toISOString();
}

function mergeSource(source: DesignSource, override: DesignScoutStoreV1['sourceOverrides'][string] | undefined): DesignSource {
  if (!override) return structuredClone(source);
  return {
    ...structuredClone(source),
    ...Object.fromEntries(Object.entries(override).filter(([key]) => key !== 'updatedAt')),
    updatedAt: override.updatedAt
  } as DesignSource;
}

export class SourceRepository {
  readonly dataRoot: string;
  readonly packageRoot: string;
  readonly storePath: string;
  readonly backupPath: string;
  readonly lockPath: string;
  readonly quarantineRoot: string;
  private readonly now: () => Date;
  private catalog: DesignSource[] = [];
  private mutationQueue: Promise<void> = Promise.resolve();

  constructor(options: RepositoryOptions = {}) {
    const moduleRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
    this.packageRoot = path.resolve(options.packageRoot ?? process.env.CHATOS_PLUGIN_ROOT ?? moduleRoot);
    this.dataRoot = path.resolve(
      options.dataRoot
      ?? process.env.WEB_DESIGN_SCOUT_DATA_DIR
      ?? process.env.CHATOS_PLUGIN_DATA_DIR
      ?? path.join(process.cwd(), '.web-design-scout-data')
    );
    this.storePath = path.join(this.dataRoot, 'store.v1.json');
    this.backupPath = path.join(this.dataRoot, 'store.v1.backup.json');
    this.lockPath = path.join(this.dataRoot, '.store.lock');
    this.quarantineRoot = path.join(this.dataRoot, 'quarantine');
    this.now = options.now ?? (() => new Date());
  }

  async initialize(): Promise<void> {
    await mkdir(this.dataRoot, { recursive: true, mode: 0o700 });
    await chmod(this.dataRoot, 0o700).catch(() => undefined);
    this.catalog = await this.loadCatalog();
    await this.readStore();
  }

  async snapshot(): Promise<{
    storeRevision: number;
    settings: ScoutSettings;
    sources: SourceView[];
    recoveredFromBackup: boolean;
  }> {
    const read = await this.readStore();
    const sources = this.effectiveSources(read.store).map(sourceView);
    return {
      storeRevision: read.store.revision,
      settings: structuredClone(read.store.settings),
      sources,
      recoveredFromBackup: read.recoveredFromBackup
    };
  }

  async search(input: SearchInput): Promise<Record<string, unknown>> {
    const read = await this.readStore();
    const filters = this.validateSearch(input, read.store.settings);
    const idSet = filters.sourceIds ? new Set(filters.sourceIds) : undefined;
    const queryTokens = (filters.query?.toLowerCase().match(/[\p{L}\p{N}-]+/gu) ?? []).filter(Boolean);
    const scored = this.effectiveSources(read.store)
      .filter((source) => !idSet || idSet.has(source.id))
      .filter((source) => !filters.enabledOnly || source.enabled)
      .filter((source) => !filters.kinds || filters.kinds.includes(source.kind))
      .filter((source) => !filters.origins || filters.origins.includes(source.origin))
      .filter((source) => !filters.visibility || filters.visibility.includes(source.visibility))
      .filter((source) => !filters.availability || filters.availability.includes(source.availability))
      .filter((source) => !filters.tags || filters.tags.some((tag) => source.tags.includes(tag)))
      .filter((source) => !filters.industries || filters.industries.some((industry) => source.industries.includes(industry)))
      .map((source) => ({ source, match: this.score(source, queryTokens) }))
      .filter((item) => queryTokens.length === 0 || item.match.score > 0)
      .sort((left, right) => right.match.score - left.match.score
        || Date.parse(right.source.verifiedAt ?? '1970-01-01') - Date.parse(left.source.verifiedAt ?? '1970-01-01')
        || left.source.title.localeCompare(right.source.title)
        || left.source.id.localeCompare(right.source.id));
    const now = this.now();
    return {
      storeRevision: read.store.revision,
      settings: structuredClone(read.store.settings),
      appliedFilters: filters,
      totalMatched: scored.length,
      sources: scored.slice(0, filters.limit).map(({ source, match }) => ({ ...sourceView(source), match })),
      warnings: [
        ...(read.recoveredFromBackup
          ? [{ code: 'RECOVERED_FROM_BACKUP', message: 'The source library was recovered from its latest valid backup.' }]
          : []),
        ...scored.slice(0, filters.limit).filter(({ source }) => isStale(source, now)).map(({ source }) => ({
          code: 'STALE_VERIFICATION', message: `${source.title} has not been verified in the last 90 days.`, sourceId: source.id
        }))
      ]
    };
  }

  async createSource(value: unknown, origin: 'ai' | 'user'): Promise<Record<string, unknown>> {
    const source = createSourcePayload(value, origin, origin === 'ai');
    const now = this.now();
    const warnings: Array<{ code: string; message: string }> = [];
    source.createdAt = now.toISOString();
    source.updatedAt = now.toISOString();
    if (source.verifiedAt && Date.parse(source.verifiedAt) > now.getTime() + 5 * 60 * 1000) {
      source.verifiedAt = now.toISOString();
      warnings.push({ code: 'VERIFICATION_TIME_ADJUSTED', message: 'verifiedAt was later than the current time and was adjusted.' });
    }
    source.id = `src_${randomUUID()}`;
    const result = await this.mutate((store) => {
      const existing = this.effectiveSources(store).find((candidate) => candidate.normalizedUrl === source.normalizedUrl);
      if (existing) return { changed: false, result: { operation: 'existing', source: sourceView(existing), warnings: [{ code: 'DUPLICATE_URL', message: 'This URL is already in the source library.' }] } };
      store.customSources.push(source);
      return { changed: true, result: { operation: 'created', source: sourceView(source), warnings } };
    });
    return { ...result.result, storeRevision: result.store.revision };
  }

  async listForSettings(input: SearchInput = {}): Promise<Record<string, unknown>> {
    const read = await this.readStore();
    const filters = this.validateSearch({ ...input, enabledOnly: false, limit: 20 }, read.store.settings);
    const queryTokens = (filters.query?.toLowerCase().match(/[\p{L}\p{N}-]+/gu) ?? []).filter(Boolean);
    const sources = this.effectiveSources(read.store)
      .filter((source) => !filters.kinds || filters.kinds.includes(source.kind))
      .filter((source) => !filters.origins || filters.origins.includes(source.origin))
      .filter((source) => !filters.visibility || filters.visibility.includes(source.visibility))
      .filter((source) => !filters.availability || filters.availability.includes(source.availability))
      .filter((source) => !filters.tags || filters.tags.some((tag) => source.tags.includes(tag)))
      .filter((source) => !filters.industries || filters.industries.some((industry) => source.industries.includes(industry)))
      .map((source) => ({ source, score: this.score(source, queryTokens).score }))
      .filter((item) => queryTokens.length === 0 || item.score > 0)
      .sort((a, b) => b.score - a.score || a.source.title.localeCompare(b.source.title))
      .map(({ source }) => sourceView(source));
    if (sources.length > 2000) throw new ScoutError('RESULT_LIMIT_EXCEEDED', 'The source library is too large to display without pagination.');
    const now = this.now();
    return {
      storeRevision: read.store.revision,
      stats: {
        total: sources.length,
        enabled: sources.filter((source) => source.enabled).length,
        builtin: sources.filter((source) => source.origin === 'builtin').length,
        user: sources.filter((source) => source.origin === 'user').length,
        ai: sources.filter((source) => source.origin === 'ai').length,
        staleVerification: sources.filter((source) => isStale(source as DesignSource, now)).length
      },
      sources,
      recoveredFromBackup: read.recoveredFromBackup
    };
  }

  async settingsSnapshot(): Promise<{ storeRevision: number; settings: ScoutSettings }> {
    const read = await this.readStore();
    return { storeRevision: read.store.revision, settings: structuredClone(read.store.settings) };
  }

  async updateSourceFromSettings(sourceId: string, expectedUpdatedAt: string, patchValue: unknown): Promise<Record<string, unknown>> {
    return this.updateSource(sourceId, expectedUpdatedAt, patchValue, true);
  }

  async updateSource(sourceId: string, expectedUpdatedAt: string, patchValue: unknown, allowEnabled = false): Promise<Record<string, unknown>> {
    const id = stringValue(sourceId, 'sourceId', 1, 160);
    const expected = timestampValue(expectedUpdatedAt, 'expectedUpdatedAt')!;
    const patch = objectValue(patchValue, 'patch');
    const allowed = ['url', 'title', 'description', 'kind', 'tags', 'industries', 'languages', 'visibility', 'availability', 'accessNote', 'usage', 'licenseNote', 'verifiedAt', ...(allowEnabled ? ['enabled'] : [])];
    rejectUnknown(patch, allowed, 'patch');
    if (Object.keys(patch).length === 0) throw new ScoutError('INVALID_ARGUMENT', 'patch must contain at least one field.', { field: 'patch' });
    if ('enabled' in patch && typeof patch.enabled !== 'boolean') throw new ScoutError('INVALID_ARGUMENT', 'enabled must be boolean.', { field: 'enabled' });
    const result = await this.mutate((store) => {
      const current = this.effectiveSources(store).find((source) => source.id === id);
      if (!current) throw new ScoutError('SOURCE_NOT_FOUND', `Source ${id} was not found.`);
      if (current.updatedAt !== expected) {
        throw new ScoutError('WRITE_CONFLICT', 'The source changed after it was read.', {
          retryable: true, currentStoreRevision: store.revision, currentSource: sourceView(current)
        });
      }
      if (current.origin === 'builtin') {
        const forbidden = Object.keys(patch).find((field) => BUILTIN_READ_ONLY_FIELDS.has(field));
        if (forbidden) throw new ScoutError('BUILTIN_FIELD_READ_ONLY', `${forbidden} is read-only for builtin sources.`, { field: forbidden });
      }
      const updatedAt = nextTimestamp(this.now(), current.updatedAt);
      const warnings: Array<{ code: string; message: string }> = [];
      const raw = { ...current, ...patch, origin: current.origin, id: current.id, enabled: typeof patch.enabled === 'boolean' ? patch.enabled : current.enabled, createdAt: current.createdAt, updatedAt };
      if ('visibility' in patch && !('availability' in patch)) {
        raw.availability = patch.visibility === 'full' ? 'available' : patch.visibility === 'unknown' ? 'unavailable' : 'limited';
      }
      for (const field of OPTIONAL_TEXT_FIELDS) if (patch[field] === null) delete raw[field];
      const next = sourcePayload(raw, current.origin, false);
      next.id = current.id;
      next.createdAt = current.createdAt;
      next.updatedAt = updatedAt;
      if (next.verifiedAt && Date.parse(next.verifiedAt) > this.now().getTime() + 5 * 60 * 1000) {
        next.verifiedAt = this.now().toISOString();
        warnings.push({ code: 'VERIFICATION_TIME_ADJUSTED', message: 'verifiedAt was later than the current time and was adjusted.' });
      }
      const duplicate = this.effectiveSources(store).find((source) => source.id !== id && source.normalizedUrl === next.normalizedUrl);
      if (duplicate) throw new ScoutError('DUPLICATE_URL', 'Another source already uses this URL.', { currentSource: sourceView(duplicate) });
      if (current.origin === 'builtin') {
        const override: Record<string, unknown> = { ...(store.sourceOverrides[id] ?? {}), updatedAt: next.updatedAt };
        for (const field of allowed.filter((field) => !BUILTIN_READ_ONLY_FIELDS.has(field))) {
          if (!(field in patch)) continue;
          if (patch[field] === null) delete override[field];
          else override[field] = next[field as keyof DesignSource];
        }
        store.sourceOverrides[id] = override as unknown as DesignScoutStoreV1['sourceOverrides'][string];
      } else {
        const index = store.customSources.findIndex((source) => source.id === id);
        store.customSources[index] = next;
      }
      return { changed: true, result: { operation: current.origin === 'builtin' ? 'overridden' : 'updated', source: sourceView(next), warnings } };
    });
    return { ...result.result, storeRevision: result.store.revision };
  }

  async setEnabled(sourceId: string, enabled: boolean): Promise<Record<string, unknown>> {
    const id = stringValue(sourceId, 'sourceId', 1, 160);
    if (typeof enabled !== 'boolean') throw new ScoutError('INVALID_ARGUMENT', 'enabled must be boolean.', { field: 'enabled' });
    const result = await this.mutate((store) => {
      const current = this.effectiveSources(store).find((source) => source.id === id);
      if (!current) throw new ScoutError('SOURCE_NOT_FOUND', `Source ${id} was not found.`);
      if (current.enabled === enabled) return { changed: false, result: { operation: 'unchanged', source: sourceView(current) } };
      const updatedAt = nextTimestamp(this.now(), current.updatedAt);
      if (current.origin === 'builtin') {
        store.sourceOverrides[id] = { ...(store.sourceOverrides[id] ?? {}), enabled, updatedAt };
      } else {
        const index = store.customSources.findIndex((source) => source.id === id);
        store.customSources[index] = { ...store.customSources[index]!, enabled, updatedAt };
      }
      return { changed: true, result: { operation: enabled ? 'enabled' : 'disabled', source: sourceView({ ...current, enabled, updatedAt }) } };
    });
    return { ...result.result, storeRevision: result.store.revision };
  }

  async deleteSource(sourceId: string, expectedUpdatedAt: string): Promise<Record<string, unknown>> {
    const id = stringValue(sourceId, 'sourceId', 1, 160);
    const expected = timestampValue(expectedUpdatedAt, 'expectedUpdatedAt')!;
    const result = await this.mutate((store) => {
      const current = this.effectiveSources(store).find((source) => source.id === id);
      if (!current) throw new ScoutError('SOURCE_NOT_FOUND', `Source ${id} was not found.`);
      if (current.origin === 'builtin') throw new ScoutError('BUILTIN_SOURCE_DELETE_FORBIDDEN', 'Builtin sources can be disabled but not deleted.');
      if (current.updatedAt !== expected) {
        throw new ScoutError('WRITE_CONFLICT', 'The source changed after it was read.', {
          retryable: true, currentStoreRevision: store.revision, currentSource: sourceView(current)
        });
      }
      store.customSources = store.customSources.filter((source) => source.id !== id);
      return { changed: true, result: { operation: 'deleted', deleted: { id, title: current.title, url: current.url, origin: current.origin } } };
    });
    return { ...result.result, storeRevision: result.store.revision };
  }

  async updateSettings(expectedRevision: number, patchValue: unknown): Promise<Record<string, unknown>> {
    if (!Number.isSafeInteger(expectedRevision) || expectedRevision < 0) {
      throw new ScoutError('INVALID_ARGUMENT', 'expectedStoreRevision must be a non-negative integer.', { field: 'expectedStoreRevision' });
    }
    const patch = objectValue(patchValue, 'patch');
    rejectUnknown(patch, Object.keys(DEFAULT_SETTINGS), 'patch');
    if (Object.keys(patch).length === 0) throw new ScoutError('INVALID_ARGUMENT', 'patch must contain at least one field.', { field: 'patch' });
    const result = await this.mutate((store) => {
      if (store.revision !== expectedRevision) {
        throw new ScoutError('WRITE_CONFLICT', 'The settings changed after they were read.', {
          retryable: true, currentStoreRevision: store.revision, currentSettings: structuredClone(store.settings)
        });
      }
      const previousSettings = structuredClone(store.settings);
      const next = { ...store.settings, ...patch };
      // Reuse strict whole-object validation through the store parser.
      const validated = storeValue({ ...store, settings: next }).settings;
      const changedFields = (Object.keys(validated) as Array<keyof ScoutSettings>)
        .filter((key) => validated[key] !== previousSettings[key]);
      if (changedFields.length === 0) return { changed: false, result: { operation: 'unchanged', previousSettings, settings: validated, changedFields } };
      store.settings = validated;
      return { changed: true, result: { operation: 'updated', previousSettings, settings: validated, changedFields } };
    });
    return { ...result.result, storeRevision: result.store.revision };
  }

  private validateSearch(input: SearchInput, settings: ScoutSettings): Required<Pick<SearchInput, 'enabledOnly' | 'limit'>> & Omit<SearchInput, 'enabledOnly' | 'limit'> {
    const value = objectValue(input, 'input');
    rejectUnknown(value, ['query', 'sourceIds', 'kinds', 'tags', 'industries', 'origins', 'visibility', 'availability', 'enabledOnly', 'limit']);
    const query = value.query === undefined ? undefined : stringValue(value.query, 'query', 0, 500);
    const enumArray = <T extends string>(raw: unknown, field: string, allowed: readonly T[], max: number): T[] | undefined => {
      if (raw === undefined) return undefined;
      const values = stringArray(raw, field, max);
      if (values.some((item) => !allowed.includes(item as T))) throw new ScoutError('INVALID_ARGUMENT', `${field} contains an invalid value.`, { field });
      return values as T[];
    };
    const sourceIds = value.sourceIds === undefined ? undefined : stringArray(value.sourceIds, 'sourceIds', 20);
    const tags = value.tags === undefined ? undefined : stringArray(value.tags, 'tags', 20);
    const industries = value.industries === undefined ? undefined : stringArray(value.industries, 'industries', 20);
    const enabledOnly = value.enabledOnly === undefined ? true : value.enabledOnly;
    if (typeof enabledOnly !== 'boolean') throw new ScoutError('INVALID_ARGUMENT', 'enabledOnly must be boolean.', { field: 'enabledOnly' });
    const limit = value.limit === undefined ? settings.maxReferencesPerTask : value.limit;
    if (!Number.isInteger(limit) || (limit as number) < 1 || (limit as number) > 20) {
      throw new ScoutError('INVALID_ARGUMENT', 'limit must be an integer between 1 and 20.', { field: 'limit' });
    }
    const kinds = enumArray(value.kinds, 'kinds', SOURCE_KINDS, 9);
    const origins = enumArray(value.origins, 'origins', SOURCE_ORIGINS, 3);
    const visibility = enumArray(value.visibility, 'visibility', SOURCE_VISIBILITIES, 4);
    const availability = enumArray(value.availability, 'availability', SOURCE_AVAILABILITIES, 3);
    return {
      ...(query ? { query } : {}), ...(sourceIds?.length ? { sourceIds } : {}),
      ...(kinds?.length ? { kinds } : {}),
      ...(tags?.length ? { tags } : {}), ...(industries?.length ? { industries } : {}),
      ...(origins?.length ? { origins } : {}),
      ...(visibility?.length ? { visibility } : {}),
      ...(availability?.length ? { availability } : {}),
      enabledOnly, limit: limit as number
    };
  }

  private score(source: DesignSource, tokens: string[]): { score: number; reasons: string[] } {
    if (tokens.length === 0) return { score: source.origin === 'builtin' ? 2 : 1, reasons: ['default'] };
    let score = 0;
    const reasons: string[] = [];
    const title = source.title.toLowerCase();
    const domain = domainFor(source.url).toLowerCase();
    const description = (source.description ?? '').toLowerCase();
    for (const token of tokens) {
      if (containsQueryToken(title, token)) { score += 8; reasons.push('title'); }
      if (containsQueryToken(domain, token)) { score += 6; reasons.push('domain'); }
      if (source.tags.some((tag) => containsQueryToken(tag, token))) { score += 5; reasons.push(`tag:${token}`); }
      if (source.industries.some((industry) => containsQueryToken(industry, token))) { score += 4; reasons.push(`industry:${token}`); }
      if (containsQueryToken(description, token)) { score += 2; reasons.push('description'); }
      if (containsQueryToken(source.kind, token)) { score += 2; reasons.push(`kind:${source.kind}`); }
    }
    return { score, reasons: [...new Set(reasons)].slice(0, 12) };
  }

  private effectiveSources(store: DesignScoutStoreV1): DesignSource[] {
    const byUrl = new Map<string, DesignSource>();
    for (const builtin of this.catalog) byUrl.set(builtin.normalizedUrl, mergeSource(builtin, store.sourceOverrides[builtin.id]));
    for (const custom of store.customSources) {
      const existing = byUrl.get(custom.normalizedUrl);
      if (existing?.origin === 'builtin') continue;
      byUrl.set(custom.normalizedUrl, structuredClone(custom));
    }
    return [...byUrl.values()];
  }

  private async loadCatalog(): Promise<DesignSource[]> {
    const catalogRoot = path.join(this.packageRoot, 'catalog');
    const names = (await readdir(catalogRoot)).filter((name) => name.endsWith('.json')).sort();
    const sources: DesignSource[] = [];
    for (const name of names) {
      const raw = JSON.parse(await readFile(path.join(catalogRoot, name), 'utf8')) as unknown;
      if (!Array.isArray(raw)) throw new ScoutError('INTERNAL_ERROR', `Catalog ${name} must contain an array.`);
      for (const item of raw) {
        const parsed = sourcePayload(item, 'builtin', false);
        const record = objectValue(item, 'catalog source');
        parsed.id = stringValue(record.id, 'id', 1, 160);
        if (!parsed.id.startsWith('builtin:')) throw new ScoutError('INTERNAL_ERROR', `Catalog source ${parsed.id} has an invalid ID.`);
        sources.push(parsed);
      }
    }
    const ids = new Set<string>();
    const urls = new Set<string>();
    for (const source of sources) {
      if (ids.has(source.id) || urls.has(source.normalizedUrl)) throw new ScoutError('INTERNAL_ERROR', `Catalog contains duplicate source ${source.id}.`);
      ids.add(source.id); urls.add(source.normalizedUrl);
    }
    return sources;
  }

  private async readStore(): Promise<StoreRead> {
    try { return { store: await this.readStoreFile(this.storePath), recoveredFromBackup: false }; }
    catch (error) {
      if ((error as NodeJS.ErrnoException).code === 'ENOENT') return { store: defaultStore(this.now().toISOString()), recoveredFromBackup: false };
      if (error instanceof ScoutError && error.code === 'UNSUPPORTED_STORE_VERSION') throw error;
      return await this.withLock(async () => await this.readStoreLocked(true));
    }
  }

  private async readStoreLocked(recover: boolean): Promise<StoreRead> {
    try { return { store: await this.readStoreFile(this.storePath), recoveredFromBackup: false }; }
    catch (error) {
      if ((error as NodeJS.ErrnoException).code === 'ENOENT') return { store: defaultStore(this.now().toISOString()), recoveredFromBackup: false };
      if (error instanceof ScoutError && error.code === 'UNSUPPORTED_STORE_VERSION') throw error;
      if (!recover) throw error;
      let backup: DesignScoutStoreV1;
      try { backup = await this.readStoreFile(this.backupPath); }
      catch { throw new ScoutError('STORE_CORRUPT', 'The source library and its backup are invalid.'); }
      await mkdir(this.quarantineRoot, { recursive: true, mode: 0o700 });
      const quarantine = path.join(this.quarantineRoot, `store.v1.corrupt-${this.now().toISOString().replace(/[:.]/g, '-')}.json`);
      await rename(this.storePath, quarantine).catch(() => undefined);
      await copyFile(this.backupPath, this.storePath);
      await chmod(this.storePath, 0o600).catch(() => undefined);
      return { store: backup, recoveredFromBackup: true };
    }
  }

  private async readStoreFile(file: string): Promise<DesignScoutStoreV1> {
    const raw = JSON.parse(await readFile(file, 'utf8')) as unknown;
    return storeValue(raw);
  }

  private async mutate<T>(operation: (store: DesignScoutStoreV1) => { changed: boolean; result: T }): Promise<{ store: DesignScoutStoreV1; result: T }> {
    const previous = this.mutationQueue;
    let releaseQueue!: () => void;
    this.mutationQueue = new Promise<void>((resolve) => { releaseQueue = resolve; });
    await previous;
    try {
      return await this.withLock(async () => {
        const read = await this.readStoreLocked(true);
        const store = structuredClone(read.store);
        const outcome = operation(store);
        if (!outcome.changed) return { store, result: outcome.result };
        store.revision += 1;
        store.updatedAt = this.now().toISOString();
        await this.writeStore(store, read.store.revision > 0 || await this.exists(this.storePath));
        return { store, result: outcome.result };
      });
    } finally {
      releaseQueue();
    }
  }

  private async writeStore(store: DesignScoutStoreV1, hasPrimary: boolean): Promise<void> {
    storeValue(store);
    if (hasPrimary) await copyFile(this.storePath, this.backupPath).catch(() => undefined);
    const temporary = path.join(this.dataRoot, `.store.${process.pid}.${randomUUID()}.tmp`);
    const body = `${JSON.stringify(store, null, 2)}\n`;
    const handle = await open(temporary, constants.O_CREAT | constants.O_EXCL | constants.O_WRONLY, 0o600);
    try { await handle.writeFile(body, 'utf8'); await handle.sync(); }
    finally { await handle.close(); }
    await rename(temporary, this.storePath);
    await chmod(this.storePath, 0o600).catch(() => undefined);
    if (!hasPrimary) await copyFile(this.storePath, this.backupPath).catch(() => undefined);
  }

  private async withLock<T>(callback: () => Promise<T>): Promise<T> {
    await mkdir(this.dataRoot, { recursive: true, mode: 0o700 });
    let release: (() => Promise<void>) | undefined;
    try {
      release = await lockfile.lock(this.dataRoot, {
        realpath: false,
        lockfilePath: this.lockPath,
        stale: 10_000,
        update: 2_500,
        retries: { retries: 5, factor: 1.5, minTimeout: 50, maxTimeout: 400 }
      });
    } catch {
      throw new ScoutError('STORE_BUSY', 'The source library is busy. Try again.', { retryable: true });
    }
    try { return await callback(); }
    finally { await release().catch(() => undefined); }
  }

  private async exists(file: string): Promise<boolean> {
    try { await access(file); return true; }
    catch { return false; }
  }
}
