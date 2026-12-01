import { createHash, randomUUID } from 'node:crypto';
import { constants } from 'node:fs';
import { chmod, mkdir, open, readFile, realpath, rename, stat, unlink } from 'node:fs/promises';
import path from 'node:path';
import lockfile from 'proper-lockfile';
import { ScoutError } from './errors.js';
import { objectValue, optionalString, rejectUnknown, stringArray, stringValue } from './source-schema.js';
import {
  RESULT_FORMATS,
  RESULT_OUTPUT_KINDS,
  RESULT_VIEWPORTS,
  type DesignResult,
  type DesignResultPage,
  type PublishReceipt,
  type ResultFormat,
  type ResultOutputKind,
  type ResultViewport,
  type RuntimeContextView
} from './types.js';

const MAX_PAGE_BYTES = 5_000_000;
const MAX_RESULT_BYTES = 50_000_000;
const MAX_PAGES_PER_RESULT = 100;
const MAX_RESULTS_PER_SCOPE = 100;

function scopeKey(context: RuntimeContextView, hostScopeId?: string): string {
  const identity = context.kind === 'project' && context.projectId
    ? `project:${context.projectId}`
    : context.kind === 'workspace' && context.workspaceId
      ? `workspace:${context.workspaceId}`
      : hostScopeId
        ? `host:${hostScopeId}`
        : 'device';
  return createHash('sha256').update(identity).digest('hex').slice(0, 24);
}

function safePagePath(value: unknown, field: string, format: ResultFormat, fallback: string): string {
  const pagePath = optionalString(value, field, 512) ?? fallback;
  const normalized = pagePath.replaceAll('\\', '/').replace(/^\.\//, '');
  if (!normalized || normalized.startsWith('/') || normalized.includes('../') || normalized === '..'
    || /^[a-z][a-z0-9+.-]*:/i.test(normalized) || /[?#\0]/.test(normalized)) {
    throw new ScoutError('INVALID_ARGUMENT', `${field} must be a safe project-relative page path.`, { field });
  }
  const expected = format === 'svg' ? '.svg' : '.html';
  if (!normalized.toLowerCase().endsWith(expected)) {
    throw new ScoutError('PAGE_FORMAT_MISMATCH', `${field} must end with ${expected}.`, { field });
  }
  return normalized;
}

function fallbackPagePath(title: string, format: ResultFormat, index: number): string {
  const extension = format === 'svg' ? 'svg' : 'html';
  if (index === 0 && format === 'html') return 'index.html';
  const slug = title.normalize('NFKD').toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '');
  return `${slug || `page-${index + 1}`}.${extension}`;
}

function contentValue(value: unknown, format: ResultFormat, field: string): string {
  if (typeof value !== 'string') throw new ScoutError('INVALID_ARGUMENT', `${field} must be a string.`, { field });
  const content = value.trim();
  const bytes = Buffer.byteLength(content, 'utf8');
  if (bytes < 1 || bytes > MAX_PAGE_BYTES) {
    throw new ScoutError('PAGE_TOO_LARGE', `${field} must be between 1 byte and ${MAX_PAGE_BYTES} bytes.`, { field });
  }
  if (format === 'svg' && !/(?:<\?xml[^>]*>\s*)?<svg[\s>]/i.test(content)) {
    throw new ScoutError('INVALID_ARGUMENT', `${field} must contain an svg root element.`, { field });
  }
  if (format === 'html' && !/(?:<!doctype\s+html[^>]*>\s*)?<html[\s>]/i.test(content)) {
    throw new ScoutError('INVALID_ARGUMENT', `${field} must contain an html root element.`, { field });
  }
  return content;
}

type PageInput = {
  key?: string;
  title: string;
  path: string;
  format: ResultFormat;
  content: string;
  pageGroup?: string;
  viewport?: ResultViewport;
  summary?: string;
};
type ResultInput = {
  title: string;
  summary?: string;
  outputKind?: ResultOutputKind;
  sourceIds: string[];
  expectedPageCount?: number;
  pages: PageInput[];
};

function resultValue(value: unknown): ResultInput {
  const item = objectValue(value, 'result');
  rejectUnknown(item, ['title', 'summary', 'outputKind', 'sourceIds', 'expectedPageCount', 'pages'], 'result');
  const title = stringValue(item.title, 'title', 1, 160);
  if (!Array.isArray(item.pages) || item.pages.length < 1 || item.pages.length > MAX_PAGES_PER_RESULT) {
    throw new ScoutError('INVALID_ARGUMENT', `pages must contain 1 to ${MAX_PAGES_PER_RESULT} pages.`, { field: 'pages' });
  }
  const pages = item.pages.map((entry, index): PageInput => {
    const page = objectValue(entry, `pages[${index}]`);
    rejectUnknown(page, ['key', 'title', 'path', 'format', 'content', 'pageGroup', 'viewport', 'summary'], `pages[${index}]`);
    const pageTitle = stringValue(page.title, `pages[${index}].title`, 1, 160);
    if (typeof page.format !== 'string' || !RESULT_FORMATS.includes(page.format as ResultFormat)) {
      throw new ScoutError('INVALID_ARGUMENT', `pages[${index}].format must be svg or html.`, { field: `pages[${index}].format` });
    }
    const format = page.format as ResultFormat;
    const viewport = optionalString(page.viewport, `pages[${index}].viewport`, 32);
    if (viewport && !RESULT_VIEWPORTS.includes(viewport as ResultViewport)) {
      throw new ScoutError('INVALID_ARGUMENT', `pages[${index}].viewport is invalid.`, { field: `pages[${index}].viewport` });
    }
    return {
      ...(optionalString(page.key, `pages[${index}].key`, 100) ? { key: optionalString(page.key, `pages[${index}].key`, 100) } : {}),
      title: pageTitle,
      path: safePagePath(page.path, `pages[${index}].path`, format, fallbackPagePath(pageTitle, format, index)),
      format,
      content: contentValue(page.content, format, `pages[${index}].content`),
      ...(optionalString(page.pageGroup, `pages[${index}].pageGroup`, 100) ? { pageGroup: optionalString(page.pageGroup, `pages[${index}].pageGroup`, 100) } : {}),
      ...(viewport ? { viewport: viewport as ResultViewport } : {}),
      ...(optionalString(page.summary, `pages[${index}].summary`, 500) ? { summary: optionalString(page.summary, `pages[${index}].summary`, 500) } : {})
    };
  });
  const duplicatePath = pages.find((page, index) => pages.findIndex((candidate) => candidate.path.toLowerCase() === page.path.toLowerCase()) !== index);
  if (duplicatePath) throw new ScoutError('DUPLICATE_PAGE_PATH', `Page path ${duplicatePath.path} is duplicated.`, { field: 'pages' });
  const duplicateKey = pages.find((page, index) => page.key && pages.findIndex((candidate) => candidate.key?.toLowerCase() === page.key?.toLowerCase()) !== index);
  if (duplicateKey) throw new ScoutError('DUPLICATE_PAGE_KEY', `Page key ${duplicateKey.key} is duplicated.`, { field: 'pages' });
  const bytes = pages.reduce((total, page) => total + Buffer.byteLength(page.content, 'utf8'), 0);
  if (bytes > MAX_RESULT_BYTES) throw new ScoutError('RESULT_TOO_LARGE', `Combined page content must not exceed ${MAX_RESULT_BYTES} bytes.`, { field: 'pages' });
  const outputKind = optionalString(item.outputKind, 'outputKind', 32);
  if (outputKind && !RESULT_OUTPUT_KINDS.includes(outputKind as ResultOutputKind)) {
    throw new ScoutError('INVALID_ARGUMENT', 'outputKind must be svg or static-site.', { field: 'outputKind' });
  }
  const expectedPageCount = item.expectedPageCount;
  if (expectedPageCount !== undefined && (!Number.isInteger(expectedPageCount) || (expectedPageCount as number) !== pages.length)) {
    throw new ScoutError('PAGE_COUNT_MISMATCH', 'expectedPageCount must equal pages.length.', { field: 'expectedPageCount' });
  }
  if (outputKind && pages.some((page) => page.format !== (outputKind === 'svg' ? 'svg' : 'html'))) {
    throw new ScoutError('PAGE_FORMAT_MISMATCH', 'Every page format must match outputKind.', { field: 'pages' });
  }
  return {
    title,
    ...(optionalString(item.summary, 'summary', 500) ? { summary: optionalString(item.summary, 'summary', 500) } : {}),
    ...(outputKind ? { outputKind: outputKind as ResultOutputKind } : {}),
    sourceIds: item.sourceIds === undefined ? [] : stringArray(item.sourceIds, 'sourceIds', 5),
    ...(expectedPageCount !== undefined ? { expectedPageCount: expectedPageCount as number } : {}),
    pages
  };
}

function pageMetadataValue(value: unknown, index: number): DesignResultPage {
  const item = objectValue(value, `pages[${index}]`);
  const format = item.format;
  if (typeof format !== 'string' || !RESULT_FORMATS.includes(format as ResultFormat)) {
    throw new ScoutError('STORE_CORRUPT', 'A design result page format is invalid.');
  }
  if (!Number.isSafeInteger(item.bytes) || (item.bytes as number) < 1 || (item.bytes as number) > MAX_PAGE_BYTES) {
    throw new ScoutError('STORE_CORRUPT', 'A design result page size is invalid.');
  }
  return {
    id: stringValue(item.id, 'pageId', 1, 160),
    ...(optionalString(item.key, 'pageKey', 100) ? { key: optionalString(item.key, 'pageKey', 100) } : {}),
    title: stringValue(item.title, 'pageTitle', 1, 160),
    path: safePagePath(item.path, 'pagePath', format as ResultFormat, ''),
    format: format as ResultFormat,
    ...(optionalString(item.pageGroup, 'pageGroup', 100) ? { pageGroup: optionalString(item.pageGroup, 'pageGroup', 100) } : {}),
    ...(optionalString(item.viewport, 'viewport', 32) ? { viewport: optionalString(item.viewport, 'viewport', 32) as ResultViewport } : {}),
    ...(optionalString(item.summary, 'pageSummary', 500) ? { summary: optionalString(item.summary, 'pageSummary', 500) } : {}),
    bytes: item.bytes as number,
    ...(optionalString(item.sha256, 'sha256', 64) ? { sha256: optionalString(item.sha256, 'sha256', 64) } : {})
  };
}

function metadataValue(value: unknown): DesignResult[] {
  if (!Array.isArray(value)) throw new ScoutError('STORE_CORRUPT', 'The design result index is invalid.');
  return value.map((entry) => {
    const item = objectValue(entry, 'result');
    if (!Array.isArray(item.pages) || item.pages.length < 1 || item.pages.length > MAX_PAGES_PER_RESULT) {
      throw new ScoutError('STORE_CORRUPT', 'A design result page list is invalid.');
    }
    const pages = item.pages.map(pageMetadataValue);
    const bytes = pages.reduce((total, page) => total + page.bytes, 0);
    if (item.bytes !== bytes || bytes > MAX_RESULT_BYTES) throw new ScoutError('STORE_CORRUPT', 'A design result size is invalid.');
    const createdAt = stringValue(item.createdAt, 'createdAt', 1, 64);
    if (!Number.isFinite(Date.parse(createdAt))) throw new ScoutError('STORE_CORRUPT', 'A design result timestamp is invalid.');
    return {
      id: stringValue(item.id, 'id', 1, 160),
      title: stringValue(item.title, 'title', 1, 160),
      ...(optionalString(item.summary, 'summary', 500) ? { summary: optionalString(item.summary, 'summary', 500) } : {}),
      ...(optionalString(item.outputKind, 'outputKind', 32) ? { outputKind: optionalString(item.outputKind, 'outputKind', 32) as ResultOutputKind } : {}),
      sourceIds: stringArray(item.sourceIds, 'sourceIds', 5),
      ...(Number.isSafeInteger(item.expectedPageCount) ? { expectedPageCount: item.expectedPageCount as number } : {}),
      pageCount: pages.length,
      createdAt: new Date(createdAt).toISOString(),
      bytes,
      pages
    };
  });
}

export class ResultRepository {
  readonly scopeRoot: string;
  readonly indexPath: string;
  readonly lockPath: string;
  private mutationQueue: Promise<void> = Promise.resolve();
  private readonly hostScopeId?: string;
  private readonly workspaceRoot?: string;

  constructor(
    dataRoot: string,
    context: RuntimeContextView,
    options: { hostScopeId?: string; workspaceRoot?: string } = {}
  ) {
    this.hostScopeId = options.hostScopeId;
    this.workspaceRoot = options.workspaceRoot;
    this.scopeRoot = path.join(path.resolve(dataRoot), 'results', scopeKey(context, options.hostScopeId));
    this.indexPath = path.join(this.scopeRoot, 'index.json');
    this.lockPath = path.join(this.scopeRoot, '.results.lock');
  }

  async initialize(): Promise<void> {
    await mkdir(this.scopeRoot, { recursive: true, mode: 0o700 });
    await chmod(this.scopeRoot, 0o700).catch(() => undefined);
  }

  async list(): Promise<DesignResult[]> {
    return (await this.readIndex()).sort((a, b) => Date.parse(b.createdAt) - Date.parse(a.createdAt));
  }

  async listForModel(value: unknown): Promise<{ totalMatched: number; results: DesignResult[]; nextCursor?: string }> {
    const input = objectValue(value, 'results');
    rejectUnknown(input, ['query', 'cursor', 'limit'], 'results');
    const query = optionalString(input.query, 'query', 160)?.toLowerCase();
    const limit = input.limit === undefined ? 20 : input.limit;
    if (!Number.isInteger(limit) || (limit as number) < 1 || (limit as number) > 20) {
      throw new ScoutError('INVALID_ARGUMENT', 'limit must be an integer between 1 and 20.', { field: 'limit' });
    }
    const cursor = input.cursor === undefined || input.cursor === null ? 0 : Number(input.cursor);
    if (!Number.isSafeInteger(cursor) || cursor < 0) {
      throw new ScoutError('INVALID_ARGUMENT', 'cursor is invalid.', { field: 'cursor' });
    }
    const matched = (await this.list()).filter((result) => !query
      || result.title.toLowerCase().includes(query)
      || result.summary?.toLowerCase().includes(query)
      || result.pages.some((page) => page.title.toLowerCase().includes(query) || page.path.toLowerCase().includes(query)));
    const end = cursor + (limit as number);
    return {
      totalMatched: matched.length,
      results: matched.slice(cursor, end),
      ...(end < matched.length ? { nextCursor: String(end) } : {})
    };
  }

  async readForModel(value: unknown): Promise<{ result: DesignResult; page: DesignResultPage; content: string }> {
    const input = objectValue(value, 'resultPage');
    rejectUnknown(input, ['resultId', 'pageId'], 'resultPage');
    const found = await this.readContent(
      stringValue(input.resultId, 'resultId', 1, 160),
      stringValue(input.pageId, 'pageId', 1, 160)
    );
    return { ...found, content: found.content.toString('utf8') };
  }

  async publishProjectFiles(value: unknown): Promise<{ operation: 'created' | 'existing'; result: DesignResult; receipt: PublishReceipt }> {
    if (!this.hostScopeId || !this.workspaceRoot) {
      throw new ScoutError('WORKSPACE_ROOT_UNAVAILABLE', 'The Host did not provide a project workspace root.', { retryable: false });
    }
    const item = objectValue(value, 'publish');
    rejectUnknown(item, ['title', 'summary', 'outputKind', 'expectedPageCount', 'sourceIds', 'pages'], 'publish');
    const outputKind = optionalString(item.outputKind, 'outputKind', 32);
    if (!outputKind || !RESULT_OUTPUT_KINDS.includes(outputKind as ResultOutputKind)) {
      throw new ScoutError('INVALID_ARGUMENT', 'outputKind must be svg or static-site.', { field: 'outputKind' });
    }
    if (!Array.isArray(item.pages) || item.pages.length < 1 || item.pages.length > MAX_PAGES_PER_RESULT) {
      throw new ScoutError('INVALID_ARGUMENT', `pages must contain 1 to ${MAX_PAGES_PER_RESULT} pages.`, { field: 'pages' });
    }
    if (!Number.isInteger(item.expectedPageCount) || item.expectedPageCount !== item.pages.length) {
      throw new ScoutError('PAGE_COUNT_MISMATCH', 'expectedPageCount must equal pages.length.', { field: 'expectedPageCount' });
    }

    const canonicalRoot = await realpath(this.workspaceRoot).catch(() => {
      throw new ScoutError('WORKSPACE_ROOT_UNAVAILABLE', 'The Host workspace root is unavailable.', { retryable: true });
    });
    const pages: Array<Record<string, unknown>> = [];
    for (let index = 0; index < item.pages.length; index += 1) {
      const raw = objectValue(item.pages[index], `pages[${index}]`);
      rejectUnknown(raw, ['key', 'title', 'path', 'format', 'pageGroup', 'viewport', 'summary'], `pages[${index}]`);
      const key = stringValue(raw.key, `pages[${index}].key`, 1, 100);
      const title = stringValue(raw.title, `pages[${index}].title`, 1, 160);
      if (typeof raw.format !== 'string' || !RESULT_FORMATS.includes(raw.format as ResultFormat)) {
        throw new ScoutError('PAGE_FORMAT_MISMATCH', `pages[${index}].format must be svg or html.`, { field: `pages[${index}].format` });
      }
      const format = raw.format as ResultFormat;
      if (format !== (outputKind === 'svg' ? 'svg' : 'html')) {
        throw new ScoutError('PAGE_FORMAT_MISMATCH', 'Every page format must match outputKind.', { field: `pages[${index}].format` });
      }
      const rawPath = stringValue(raw.path, `pages[${index}].path`, 1, 512).replaceAll('\\', '/').replace(/^\.\//, '');
      if (rawPath.startsWith('/') || rawPath === '..' || rawPath.includes('../') || /^[a-z][a-z0-9+.-]*:/i.test(rawPath) || /[?#\0]/.test(rawPath)) {
        throw new ScoutError('PAGE_PATH_OUTSIDE_WORKSPACE', `pages[${index}].path must be project-relative.`, { field: `pages[${index}].path` });
      }
      if (rawPath.split('/').some((segment) => segment.toLowerCase() === '_verification')) {
        throw new ScoutError('VERIFICATION_FILE_FORBIDDEN', 'Verification files cannot be published as design pages.', { field: `pages[${index}].path` });
      }
      const pagePath = safePagePath(rawPath, `pages[${index}].path`, format, '');
      const requested = path.resolve(canonicalRoot, pagePath);
      const canonicalFile = await realpath(requested).catch((error: NodeJS.ErrnoException) => {
        if (error.code === 'ENOENT') {
          throw new ScoutError('PAGE_FILE_NOT_FOUND', `Page file ${pagePath} was not found.`, { field: `pages[${index}].path` });
        }
        throw new ScoutError('PAGE_PATH_OUTSIDE_WORKSPACE', `Page file ${pagePath} is unavailable.`, { field: `pages[${index}].path` });
      });
      const relative = path.relative(canonicalRoot, canonicalFile);
      if (!relative || relative.startsWith('..') || path.isAbsolute(relative)) {
        throw new ScoutError('PAGE_PATH_OUTSIDE_WORKSPACE', `Page file ${pagePath} is outside the project workspace.`, { field: `pages[${index}].path` });
      }
      const fileStat = await stat(canonicalFile);
      if (!fileStat.isFile()) {
        throw new ScoutError('PAGE_FILE_NOT_FOUND', `Page file ${pagePath} is not a regular file.`, { field: `pages[${index}].path` });
      }
      if (fileStat.size < 1 || fileStat.size > MAX_PAGE_BYTES) {
        throw new ScoutError('PAGE_TOO_LARGE', `Page file ${pagePath} exceeds the size limit.`, { field: `pages[${index}].path` });
      }
      const content = contentValue(await readFile(canonicalFile, 'utf8'), format, `pages[${index}].content`);
      pages.push({
        key,
        title,
        path: pagePath,
        format,
        content,
        ...(optionalString(raw.pageGroup, `pages[${index}].pageGroup`, 100) ? { pageGroup: optionalString(raw.pageGroup, `pages[${index}].pageGroup`, 100) } : {}),
        ...(optionalString(raw.viewport, `pages[${index}].viewport`, 32) ? { viewport: optionalString(raw.viewport, `pages[${index}].viewport`, 32) } : {}),
        ...(optionalString(raw.summary, `pages[${index}].summary`, 500) ? { summary: optionalString(raw.summary, `pages[${index}].summary`, 500) } : {})
      });
    }

    const saved = await this.save({
      title: item.title,
      summary: item.summary,
      outputKind,
      expectedPageCount: item.expectedPageCount,
      sourceIds: item.sourceIds,
      pages
    });
    const receipt: PublishReceipt = {
      receiptId: `receipt_${randomUUID()}`,
      resultId: saved.result.id,
      expectedPageCount: item.expectedPageCount as number,
      acceptedPageCount: saved.result.pages.length,
      rejectedPages: [],
      publishedAt: saved.result.createdAt,
      verified: true
    };
    return { ...saved, receipt };
  }

  async save(value: unknown): Promise<{ operation: 'created' | 'existing'; result: DesignResult }> {
    const input = resultValue(value);
    const previous = this.mutationQueue;
    let releaseQueue!: () => void;
    this.mutationQueue = new Promise<void>((resolve) => { releaseQueue = resolve; });
    await previous;
    try {
      return await this.withLock(async () => {
        const index = await this.readIndex();
        const inputHashes = input.pages.map((page) => createHash('sha256').update(page.content).digest('hex'));
        const existing = index.find((candidate) =>
          candidate.title === input.title
          && candidate.outputKind === input.outputKind
          && candidate.pages.length === input.pages.length
          && candidate.pages.every((page, pageIndex) =>
            page.path === input.pages[pageIndex]!.path
            && page.format === input.pages[pageIndex]!.format
            && page.sha256 === inputHashes[pageIndex]
          )
        );
        if (existing) return { operation: 'existing', result: existing };
        if (index.length >= MAX_RESULTS_PER_SCOPE) {
          throw new ScoutError('RESULT_LIMIT_EXCEEDED', `This project already contains ${MAX_RESULTS_PER_SCOPE} saved design result sets.`);
        }
        const id = `result_${randomUUID()}`;
        const createdAt = new Date().toISOString();
        const pages: DesignResultPage[] = input.pages.map((page, pageIndex) => ({
          id: `page_${randomUUID()}`,
          ...(page.key ? { key: page.key } : {}),
          title: page.title,
          path: page.path,
          format: page.format,
          ...(page.pageGroup ? { pageGroup: page.pageGroup } : {}),
          ...(page.viewport ? { viewport: page.viewport } : {}),
          ...(page.summary ? { summary: page.summary } : {}),
          bytes: Buffer.byteLength(page.content, 'utf8'),
          sha256: inputHashes[pageIndex]
        }));
        const result: DesignResult = {
          id,
          title: input.title,
          ...(input.summary ? { summary: input.summary } : {}),
          ...(input.outputKind ? { outputKind: input.outputKind } : {}),
          sourceIds: input.sourceIds,
          ...(input.expectedPageCount ? { expectedPageCount: input.expectedPageCount } : {}),
          pageCount: pages.length,
          createdAt,
          bytes: pages.reduce((total, page) => total + page.bytes, 0),
          pages
        };
        const written: string[] = [];
        try {
          for (let pageIndex = 0; pageIndex < pages.length; pageIndex += 1) {
            const target = this.contentPath(result.id, pages[pageIndex]!);
            await this.atomicWrite(target, `${input.pages[pageIndex]!.content}\n`);
            written.push(target);
          }
          await this.atomicWrite(this.indexPath, `${JSON.stringify([...index, result], null, 2)}\n`);
        } catch (error) {
          await Promise.all(written.map((target) => unlink(target).catch(() => undefined)));
          throw error;
        }
        return { operation: 'created', result };
      });
    } finally {
      releaseQueue();
    }
  }

  async readContent(resultIdValue: string, pageIdValue: string): Promise<{ result: DesignResult; page: DesignResultPage; content: Buffer }> {
    const resultId = stringValue(resultIdValue, 'resultId', 1, 160);
    const pageId = stringValue(pageIdValue, 'pageId', 1, 160);
    const result = (await this.readIndex()).find((item) => item.id === resultId);
    const page = result?.pages.find((item) => item.id === pageId);
    if (!result || !page) throw new ScoutError('RESULT_NOT_FOUND', `Design result page ${resultId}/${pageId} was not found.`);
    return { result, page, content: await readFile(this.contentPath(result.id, page)) };
  }

  async delete(resultIdValue: string, expectedCreatedAtValue: string): Promise<{ operation: 'deleted'; deletedResultId: string }> {
    const resultId = stringValue(resultIdValue, 'resultId', 1, 160);
    const expectedCreatedAt = stringValue(expectedCreatedAtValue, 'expectedCreatedAt', 1, 64);
    const previous = this.mutationQueue;
    let releaseQueue!: () => void;
    this.mutationQueue = new Promise<void>((resolve) => { releaseQueue = resolve; });
    await previous;
    try {
      return await this.withLock(async () => {
        const index = await this.readIndex();
        const result = index.find((item) => item.id === resultId);
        if (!result) throw new ScoutError('RESULT_NOT_FOUND', `Design result ${resultId} was not found.`);
        if (result.createdAt !== expectedCreatedAt) {
          throw new ScoutError('WRITE_CONFLICT', 'The design result changed before it could be deleted.', { retryable: true });
        }
        await this.atomicWrite(this.indexPath, `${JSON.stringify(index.filter((item) => item.id !== resultId), null, 2)}\n`);
        await Promise.all(result.pages.map((page) => unlink(this.contentPath(result.id, page)).catch(() => undefined)));
        return { operation: 'deleted', deletedResultId: resultId };
      });
    } finally {
      releaseQueue();
    }
  }

  private contentPath(resultId: string, page: Pick<DesignResultPage, 'id' | 'format'>): string {
    return path.join(this.scopeRoot, `${resultId}.${page.id}.${page.format === 'svg' ? 'svg' : 'html'}`);
  }

  private async readIndex(): Promise<DesignResult[]> {
    try { return metadataValue(JSON.parse(await readFile(this.indexPath, 'utf8')) as unknown); }
    catch (error) {
      if ((error as NodeJS.ErrnoException).code === 'ENOENT') return [];
      if (error instanceof ScoutError) throw error;
      throw new ScoutError('STORE_CORRUPT', 'The design result index is invalid.');
    }
  }

  private async atomicWrite(target: string, body: string): Promise<void> {
    const temporary = path.join(this.scopeRoot, `.${path.basename(target)}.${process.pid}.${randomUUID()}.tmp`);
    const handle = await open(temporary, constants.O_CREAT | constants.O_EXCL | constants.O_WRONLY, 0o600);
    try { await handle.writeFile(body, 'utf8'); await handle.sync(); }
    finally { await handle.close(); }
    await rename(temporary, target);
    await chmod(target, 0o600).catch(() => undefined);
  }

  private async withLock<T>(callback: () => Promise<T>): Promise<T> {
    let release: (() => Promise<void>) | undefined;
    try {
      release = await lockfile.lock(this.scopeRoot, {
        realpath: false,
        lockfilePath: this.lockPath,
        stale: 10_000,
        update: 2_500,
        retries: { retries: 5, factor: 1.5, minTimeout: 50, maxTimeout: 400 }
      });
    } catch {
      throw new ScoutError('STORE_BUSY', 'The design result library is busy. Try again.', { retryable: true });
    }
    try { return await callback(); }
    finally { await release().catch(() => undefined); }
  }
}
