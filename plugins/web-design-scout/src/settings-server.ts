import { createHmac, timingSafeEqual } from 'node:crypto';
import { createServer, type IncomingMessage, type ServerResponse } from 'node:http';
import { readFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { publicError, ScoutError } from './errors.js';
import { readRuntimeEnvironment } from './runtime-context.js';
import { ResultRepository } from './result-repository.js';
import { SourceRepository, type SearchInput } from './source-repository.js';
import { SOURCE_AVAILABILITIES, SOURCE_KINDS, SOURCE_ORIGINS, SOURCE_VISIBILITIES } from './types.js';

const packageRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const uiRoot = path.join(packageRoot, 'ui');
const host = process.env.CHATOS_PLUGIN_APP_HOST?.trim() || '127.0.0.1';
const rawPort = process.env.CHATOS_PLUGIN_APP_PORT ?? '4196';
const port = Number(rawPort);
const healthPath = process.env.CHATOS_PLUGIN_APP_HEALTH_PATH?.trim() || '/api/health';
const token = process.env.CHATOS_PLUGIN_APP_TOKEN;
if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error(`Invalid local HTTP port: ${rawPort}`);
if (!['127.0.0.1', '::1', 'localhost'].includes(host)) throw new Error('Settings service must use a loopback host.');

const repository = new SourceRepository({ packageRoot });
const runtime = readRuntimeEnvironment();
const runtimeContext = Object.freeze(runtime.publicContext);
await repository.initialize();
const resultRepository = new ResultRepository(repository.dataRoot, runtimeContext, {
  hostScopeId: runtime.scopeId,
  workspaceRoot: runtime.workspaceRoot
});
await resultRepository.initialize();

function headers(response: ServerResponse, contentType = 'application/json; charset=utf-8'): void {
  response.setHeader('Content-Type', contentType);
  response.setHeader('Cache-Control', 'no-store');
  response.setHeader('X-Content-Type-Options', 'nosniff');
  response.setHeader('Referrer-Policy', 'no-referrer');
  response.setHeader('Content-Security-Policy', "default-src 'self'; style-src 'self'; script-src 'self'; img-src 'self' data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'");
}

function send(response: ServerResponse, status: number, value: unknown): void {
  headers(response);
  response.statusCode = status;
  response.end(`${JSON.stringify(value)}\n`);
}

function sendResult(response: ServerResponse, format: 'svg' | 'html', content: Buffer, download: boolean, id: string): void {
  response.setHeader('Content-Type', format === 'svg' ? 'image/svg+xml; charset=utf-8' : 'text/html; charset=utf-8');
  response.setHeader('Cache-Control', 'no-store');
  response.setHeader('X-Content-Type-Options', 'nosniff');
  response.setHeader('Referrer-Policy', 'no-referrer');
  response.setHeader('Content-Security-Policy', format === 'svg'
    ? "sandbox; default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:"
    : "sandbox allow-scripts; default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:; font-src data:");
  if (download) response.setHeader('Content-Disposition', `attachment; filename="${id}.${format === 'svg' ? 'svg' : 'html'}"`);
  response.statusCode = 200;
  response.end(content);
}

function safeEqual(left: string | undefined, right: string): boolean {
  if (left === undefined) return false;
  const a = Buffer.from(left); const b = Buffer.from(right);
  return a.length === b.length && timingSafeEqual(a, b);
}

function cookie(request: IncomingMessage, name: string): string | undefined {
  return request.headers.cookie?.split(';').map((part) => part.trim().split('='))
    .find(([key]) => key === name)?.slice(1).join('=');
}

function authenticate(request: IncomingMessage, response: ServerResponse, pathname: string): boolean {
  if (!token) return true;
  const challenge = request.headers['x-chatos-plugin-challenge'];
  if (pathname === healthPath && typeof challenge === 'string' && /^[A-Za-z0-9_-]{32,128}$/.test(challenge)) {
    response.setHeader('X-ChatOS-Plugin-Proof', createHmac('sha256', token).update(challenge).digest('base64url'));
    return true;
  }
  const headerToken = typeof request.headers['x-chatos-plugin-token'] === 'string' ? request.headers['x-chatos-plugin-token'] : undefined;
  if (!safeEqual(headerToken, token) && !safeEqual(cookie(request, 'CHATOS_PLUGIN_APP_SESSION'), token)) {
    send(response, 401, { error: { code: 'UNAUTHORIZED', message: 'Authentication required.', retryable: false } });
    return false;
  }
  if (safeEqual(headerToken, token)) response.setHeader('Set-Cookie', `CHATOS_PLUGIN_APP_SESSION=${token}; HttpOnly; SameSite=Strict; Path=/`);
  return true;
}

function sameOrigin(request: IncomingMessage): boolean {
  const origin = request.headers.origin;
  if (!origin) return true;
  try {
    const value = new URL(origin);
    return ['127.0.0.1', '::1', 'localhost'].includes(value.hostname) && Number(value.port || (value.protocol === 'https:' ? 443 : 80)) === port;
  } catch { return false; }
}

async function jsonBody(request: IncomingMessage): Promise<unknown> {
  if (!String(request.headers['content-type'] ?? '').toLowerCase().startsWith('application/json')) {
    throw new ScoutError('INVALID_ARGUMENT', 'Write requests must use application/json.', { field: 'content-type' });
  }
  const chunks: Buffer[] = []; let size = 0;
  for await (const chunk of request) {
    const value = Buffer.from(chunk); size += value.length;
    if (size > 65_536) throw new ScoutError('INVALID_ARGUMENT', 'JSON request body exceeds 64 KiB.');
    chunks.push(value);
  }
  try { return JSON.parse(Buffer.concat(chunks).toString('utf8') || '{}') as unknown; }
  catch { throw new ScoutError('INVALID_ARGUMENT', 'Request body must be valid JSON.'); }
}

function objectBody(value: unknown): Record<string, unknown> {
  if (!value || typeof value !== 'object' || Array.isArray(value)) throw new ScoutError('INVALID_ARGUMENT', 'Request body must be an object.');
  return value as Record<string, unknown>;
}

function csv<T extends string>(value: string | null, allowed: readonly T[], field: string): T[] | undefined {
  if (!value) return undefined;
  const items = [...new Set(value.split(',').map((item) => item.trim()).filter(Boolean))];
  if (items.some((item) => !allowed.includes(item as T))) throw new ScoutError('INVALID_ARGUMENT', `${field} contains an invalid value.`, { field });
  return items as T[];
}

function statusFor(error: unknown): number {
  if (!(error instanceof ScoutError)) return 500;
  if (error.code === 'INVALID_ARGUMENT' && error.details.field === 'content-type') return 415;
  if (['SOURCE_NOT_FOUND', 'RESULT_NOT_FOUND'].includes(error.code)) return 404;
  if (['DUPLICATE_URL', 'WRITE_CONFLICT', 'BUILTIN_FIELD_READ_ONLY', 'BUILTIN_SOURCE_DELETE_FORBIDDEN'].includes(error.code)) return 409;
  if (error.code === 'STORE_BUSY') return 423;
  if (['STORE_CORRUPT', 'UNSUPPORTED_STORE_VERSION'].includes(error.code)) return 503;
  return error.code === 'INTERNAL_ERROR' ? 500 : 400;
}

async function staticAsset(pathname: string, response: ServerResponse): Promise<boolean> {
  const names: Record<string, [string, string]> = {
    '/': ['index.html', 'text/html; charset=utf-8'], '/index.html': ['index.html', 'text/html; charset=utf-8'],
    '/app.css': ['app.css', 'text/css; charset=utf-8'], '/app.js': ['app.js', 'text/javascript; charset=utf-8']
  };
  const asset = names[pathname];
  if (!asset) return false;
  headers(response, asset[1]);
  response.end(await readFile(path.join(uiRoot, asset[0])));
  return true;
}

const server = createServer(async (request, response) => {
  const url = new URL(request.url ?? '/', `http://${host}:${port}`);
  try {
    if (!authenticate(request, response, url.pathname)) return;
    if (!sameOrigin(request)) { send(response, 403, { error: { code: 'FORBIDDEN_ORIGIN', message: 'Cross-origin requests are not allowed.', retryable: false } }); return; }
    if (request.method === 'GET' && url.pathname === healthPath) { send(response, 200, { ok: true, service: 'web-design-scout' }); return; }
    if (request.method === 'GET' && url.pathname === '/api/context') { send(response, 200, runtimeContext); return; }
    if (request.method === 'GET' && url.pathname === '/api/settings') { send(response, 200, await repository.settingsSnapshot()); return; }
    if (request.method === 'GET' && url.pathname === '/api/results') {
      const results = (await resultRepository.list()).map((result) => ({
        ...result,
        pages: result.pages.map((page) => ({
          ...page,
          previewPath: `/api/results/${encodeURIComponent(result.id)}/pages/${encodeURIComponent(page.id)}/content`,
          downloadPath: `/api/results/${encodeURIComponent(result.id)}/pages/${encodeURIComponent(page.id)}/download`
        }))
      }));
      send(response, 200, { results }); return;
    }
    const resultMatch = url.pathname.match(/^\/api\/results\/([^/]+)\/pages\/([^/]+)\/(content|download)$/);
    if (resultMatch && request.method === 'GET') {
      const found = await resultRepository.readContent(decodeURIComponent(resultMatch[1]!), decodeURIComponent(resultMatch[2]!));
      sendResult(response, found.page.format, found.content, resultMatch[3] === 'download', found.page.id); return;
    }
    const resultDeleteMatch = url.pathname.match(/^\/api\/results\/([^/]+)$/);
    if (resultDeleteMatch && request.method === 'DELETE') {
      const body = objectBody(await jsonBody(request));
      send(response, 200, await resultRepository.delete(
        decodeURIComponent(resultDeleteMatch[1]!),
        String(body.expectedCreatedAt ?? '')
      ));
      return;
    }
    if (request.method === 'GET' && url.pathname === '/api/sources') {
      const enabled = url.searchParams.get('enabled');
      if (enabled && !['true', 'false', 'all'].includes(enabled)) throw new ScoutError('INVALID_ARGUMENT', 'enabled must be true, false, or all.', { field: 'enabled' });
      const kinds = csv(url.searchParams.get('kind'), SOURCE_KINDS, 'kind');
      const origins = csv(url.searchParams.get('origin'), SOURCE_ORIGINS, 'origin');
      const visibility = csv(url.searchParams.get('visibility'), SOURCE_VISIBILITIES, 'visibility');
      const availability = csv(url.searchParams.get('availability'), SOURCE_AVAILABILITIES, 'availability');
      const input: SearchInput = {
        ...(url.searchParams.get('q') ? { query: url.searchParams.get('q')! } : {}),
        ...(kinds ? { kinds } : {}), ...(origins ? { origins } : {}), ...(visibility ? { visibility } : {}),
        ...(availability ? { availability } : {})
      };
      const result = await repository.listForSettings(input) as { sources: Array<{ enabled: boolean; origin: string; verifiedAt?: string }>; stats: Record<string, number> } & Record<string, unknown>;
      if (enabled && enabled !== 'all') result.sources = result.sources.filter((source) => source.enabled === (enabled === 'true'));
      const staleBefore = Date.now() - 90 * 24 * 60 * 60 * 1000;
      result.stats = {
        total: result.sources.length,
        enabled: result.sources.filter((source) => source.enabled).length,
        builtin: result.sources.filter((source) => source.origin === 'builtin').length,
        user: result.sources.filter((source) => source.origin === 'user').length,
        ai: result.sources.filter((source) => source.origin === 'ai').length,
        staleVerification: result.sources.filter((source) => source.origin !== 'builtin' && (!source.verifiedAt || Date.parse(source.verifiedAt) < staleBefore)).length
      };
      send(response, 200, result); return;
    }
    if (request.method === 'POST' && url.pathname === '/api/sources') {
      send(response, 201, await repository.createSource(await jsonBody(request), 'user')); return;
    }
    if (request.method === 'PATCH' && url.pathname === '/api/settings') {
      const body = objectBody(await jsonBody(request));
      send(response, 200, await repository.updateSettings(Number(body.expectedStoreRevision), body.patch)); return;
    }
    const sourceMatch = url.pathname.match(/^\/api\/sources\/([^/]+)$/);
    if (sourceMatch && request.method === 'PATCH') {
      const body = objectBody(await jsonBody(request));
      send(response, 200, await repository.updateSourceFromSettings(decodeURIComponent(sourceMatch[1]!), String(body.expectedUpdatedAt ?? ''), body.patch)); return;
    }
    if (sourceMatch && request.method === 'DELETE') {
      const body = objectBody(await jsonBody(request));
      send(response, 200, await repository.deleteSource(decodeURIComponent(sourceMatch[1]!), String(body.expectedUpdatedAt ?? ''))); return;
    }
    if (request.method === 'GET' && await staticAsset(url.pathname, response)) return;
    send(response, 404, { error: { code: 'NOT_FOUND', message: 'Not found.', retryable: false } });
  } catch (error) { send(response, statusFor(error), publicError(error)); }
});

server.listen(port, host, () => process.stdout.write(`Web Design Scout is available at http://${host}:${port}\n`));
for (const signal of ['SIGINT', 'SIGTERM'] as const) process.once(signal, () => server.close(() => process.exit(0)));
