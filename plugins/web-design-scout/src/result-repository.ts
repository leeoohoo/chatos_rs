import { createHash, randomUUID } from 'node:crypto';
import { constants } from 'node:fs';
import { chmod, mkdir, open, readFile, rename, unlink } from 'node:fs/promises';
import path from 'node:path';
import lockfile from 'proper-lockfile';
import { ScoutError } from './errors.js';
import { objectValue, optionalString, rejectUnknown, stringArray, stringValue } from './source-schema.js';
import { RESULT_FORMATS, type DesignResult, type DesignResultPage, type ResultFormat, type RuntimeContextView } from './types.js';

const MAX_PAGE_BYTES = 1_000_000;
const MAX_RESULT_BYTES = 5_000_000;
const MAX_PAGES_PER_RESULT = 20;
const MAX_RESULTS_PER_SCOPE = 100;

function scopeKey(context: RuntimeContextView): string {
  const identity = context.kind === 'project' && context.projectId
    ? `project:${context.projectId}`
    : context.kind === 'workspace' && context.workspaceId
      ? `workspace:${context.workspaceId}`
      : 'device';
  return createHash('sha256').update(identity).digest('hex').slice(0, 24);
}

function safePagePath(value: unknown, field: string, format: ResultFormat, fallback: string): string {
  const pagePath = optionalString(value, field, 240) ?? fallback;
  const normalized = pagePath.replaceAll('\\', '/').replace(/^\.\//, '');
  if (!normalized || normalized.startsWith('/') || normalized.includes('../') || normalized === '..'
    || /^[a-z][a-z0-9+.-]*:/i.test(normalized) || /[?#\0]/.test(normalized)) {
    throw new ScoutError('INVALID_ARGUMENT', `${field} must be a safe project-relative page path.`, { field });
  }
  const expected = format === 'svg' ? '.svg' : '.html';
  if (!normalized.toLowerCase().endsWith(expected)) {
    throw new ScoutError('INVALID_ARGUMENT', `${field} must end with ${expected}.`, { field });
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
    throw new ScoutError('INVALID_ARGUMENT', `${field} must be between 1 byte and ${MAX_PAGE_BYTES} bytes.`, { field });
  }
  if (format === 'svg' && !/(?:<\?xml[^>]*>\s*)?<svg[\s>]/i.test(content)) {
    throw new ScoutError('INVALID_ARGUMENT', `${field} must contain an svg root element.`, { field });
  }
  if (format === 'html' && !/(?:<!doctype\s+html[^>]*>\s*)?<html[\s>]/i.test(content)) {
    throw new ScoutError('INVALID_ARGUMENT', `${field} must contain an html root element.`, { field });
  }
  return content;
}

type PageInput = { title: string; path: string; format: ResultFormat; content: string; summary?: string };
type ResultInput = { title: string; summary?: string; sourceIds: string[]; pages: PageInput[] };

function resultValue(value: unknown): ResultInput {
  const item = objectValue(value, 'result');
  rejectUnknown(item, ['title', 'summary', 'sourceIds', 'pages'], 'result');
  const title = stringValue(item.title, 'title', 1, 160);
  if (!Array.isArray(item.pages) || item.pages.length < 1 || item.pages.length > MAX_PAGES_PER_RESULT) {
    throw new ScoutError('INVALID_ARGUMENT', `pages must contain 1 to ${MAX_PAGES_PER_RESULT} pages.`, { field: 'pages' });
  }
  const pages = item.pages.map((entry, index): PageInput => {
    const page = objectValue(entry, `pages[${index}]`);
    rejectUnknown(page, ['title', 'path', 'format', 'content', 'summary'], `pages[${index}]`);
    const pageTitle = stringValue(page.title, `pages[${index}].title`, 1, 160);
    if (typeof page.format !== 'string' || !RESULT_FORMATS.includes(page.format as ResultFormat)) {
      throw new ScoutError('INVALID_ARGUMENT', `pages[${index}].format must be svg or html.`, { field: `pages[${index}].format` });
    }
    const format = page.format as ResultFormat;
    return {
      title: pageTitle,
      path: safePagePath(page.path, `pages[${index}].path`, format, fallbackPagePath(pageTitle, format, index)),
      format,
      content: contentValue(page.content, format, `pages[${index}].content`),
      ...(optionalString(page.summary, `pages[${index}].summary`, 500) ? { summary: optionalString(page.summary, `pages[${index}].summary`, 500) } : {})
    };
  });
  const duplicatePath = pages.find((page, index) => pages.findIndex((candidate) => candidate.path.toLowerCase() === page.path.toLowerCase()) !== index);
  if (duplicatePath) throw new ScoutError('INVALID_ARGUMENT', `Page path ${duplicatePath.path} is duplicated.`, { field: 'pages' });
  const bytes = pages.reduce((total, page) => total + Buffer.byteLength(page.content, 'utf8'), 0);
  if (bytes > MAX_RESULT_BYTES) throw new ScoutError('INVALID_ARGUMENT', `Combined page content must not exceed ${MAX_RESULT_BYTES} bytes.`, { field: 'pages' });
  return {
    title,
    ...(optionalString(item.summary, 'summary', 500) ? { summary: optionalString(item.summary, 'summary', 500) } : {}),
    sourceIds: item.sourceIds === undefined ? [] : stringArray(item.sourceIds, 'sourceIds', 5),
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
    title: stringValue(item.title, 'pageTitle', 1, 160),
    path: safePagePath(item.path, 'pagePath', format as ResultFormat, ''),
    format: format as ResultFormat,
    ...(optionalString(item.summary, 'pageSummary', 500) ? { summary: optionalString(item.summary, 'pageSummary', 500) } : {}),
    bytes: item.bytes as number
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
      sourceIds: stringArray(item.sourceIds, 'sourceIds', 5),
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

  constructor(dataRoot: string, context: RuntimeContextView) {
    this.scopeRoot = path.join(path.resolve(dataRoot), 'results', scopeKey(context));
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

  async listForModel(value: unknown): Promise<{ totalMatched: number; results: DesignResult[] }> {
    const input = objectValue(value, 'results');
    rejectUnknown(input, ['query', 'limit'], 'results');
    const query = optionalString(input.query, 'query', 160)?.toLowerCase();
    const limit = input.limit === undefined ? 20 : input.limit;
    if (!Number.isInteger(limit) || (limit as number) < 1 || (limit as number) > 20) {
      throw new ScoutError('INVALID_ARGUMENT', 'limit must be an integer between 1 and 20.', { field: 'limit' });
    }
    const matched = (await this.list()).filter((result) => !query
      || result.title.toLowerCase().includes(query)
      || result.summary?.toLowerCase().includes(query)
      || result.pages.some((page) => page.title.toLowerCase().includes(query) || page.path.toLowerCase().includes(query)));
    return { totalMatched: matched.length, results: matched.slice(0, limit as number) };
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

  async save(value: unknown): Promise<{ operation: 'created'; result: DesignResult }> {
    const input = resultValue(value);
    const previous = this.mutationQueue;
    let releaseQueue!: () => void;
    this.mutationQueue = new Promise<void>((resolve) => { releaseQueue = resolve; });
    await previous;
    try {
      return await this.withLock(async () => {
        const index = await this.readIndex();
        if (index.length >= MAX_RESULTS_PER_SCOPE) {
          throw new ScoutError('RESULT_LIMIT_EXCEEDED', `This project already contains ${MAX_RESULTS_PER_SCOPE} saved design result sets.`);
        }
        const id = `result_${randomUUID()}`;
        const createdAt = new Date().toISOString();
        const pages: DesignResultPage[] = input.pages.map((page) => ({
          id: `page_${randomUUID()}`,
          title: page.title,
          path: page.path,
          format: page.format,
          ...(page.summary ? { summary: page.summary } : {}),
          bytes: Buffer.byteLength(page.content, 'utf8')
        }));
        const result: DesignResult = {
          id,
          title: input.title,
          ...(input.summary ? { summary: input.summary } : {}),
          sourceIds: input.sourceIds,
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
