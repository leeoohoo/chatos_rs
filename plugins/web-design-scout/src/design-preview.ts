import { randomBytes } from 'node:crypto';
import { createServer } from 'node:http';
import { DesignLibrary, siteRequestPath, type Selection } from './design-library.js';
import { ScoutError } from './errors.js';

type Grant = { url: string; origin: string; close: () => void };

export class DesignPreviews {
  private readonly active = new Map<string, Set<Grant>>();
  private opening = 0;

  constructor(private readonly library: DesignLibrary, private readonly parentOrigin: string) {}

  async open(selection: Selection, title?: string, variant?: string, route?: string) {
    const preview = await this.library.preview(selection, title, variant, route);
    if (this.opening + [...this.active.values()].reduce((count, grants) => count + grants.size, 0) >= 20) {
      throw new ScoutError('STORE_BUSY', 'Close another preview before opening a new one.');
    }
    this.opening++;
    try {
      return await this.serve(selection, preview);
    } finally {
      this.opening--;
    }
  }

  private async serve(selection: Selection, preview: Awaited<ReturnType<DesignLibrary['preview']>>) {
    const paths = new Set(preview.paths);
    const token = randomBytes(32).toString('base64url');
    const cookieName = 'scout_' + randomBytes(8).toString('hex');
    const destination = preview.kind === 'svg' ? '/.board'
      : '/' + preview.target.split('/').map(encodeURIComponent).join('/');
    const server = createServer(async (request, response) => {
      response.setHeader('Cache-Control', 'no-store');
      response.setHeader('X-Content-Type-Options', 'nosniff');
      response.setHeader('Referrer-Policy', 'no-referrer');
      response.setHeader('Content-Security-Policy', "default-src 'none'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; font-src 'self' data:; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors " + this.parentOrigin);
      try {
        if (request.method !== 'GET' && request.method !== 'HEAD') { response.writeHead(405).end(); return; }
        const incoming = new URL(request.url ?? '/', origin);
        if (request.headers.host !== new URL(origin).host || incoming.origin !== origin) {
          response.writeHead(403).end(); return;
        }
        if (incoming.pathname === '/.preview/' + token) {
          response.writeHead(302, {
            Location: destination,
            'Set-Cookie': cookieName + '=' + token + '; HttpOnly; SameSite=Strict; Path=/; Max-Age=600'
          }).end();
          return;
        }
        if (!request.headers.cookie?.split(/;\s*/).includes(cookieName + '=' + token)) {
          response.writeHead(403).end(); return;
        }
        if (preview.kind === 'svg' && incoming.pathname === '/.board') {
          response.setHeader('Content-Type', 'text/html; charset=utf-8');
          response.end(request.method === 'GET' ? '<!doctype html><meta name="viewport" content="width=device-width, initial-scale=1"><title>SVG</title><style>body{margin:0}img{display:block;width:100%;height:100vh;object-fit:contain}</style><img src="/board.svg" alt="SVG board">' : undefined);
          return;
        }
        if (preview.kind === 'svg' && incoming.pathname !== '/board.svg') {
          response.writeHead(404).end(); return;
        }
        const target = preview.kind === 'svg' ? preview.target : siteRequestPath(incoming.pathname, preview.entry, paths);
        const file = await this.library.openFile(selection, target);
        if (file.mediaType === 'image/svg+xml') {
          response.setHeader('Content-Security-Policy', "sandbox; default-src 'none'; style-src 'unsafe-inline'; img-src data:; frame-ancestors " + this.parentOrigin);
        }
        response.setHeader('Content-Type', file.mediaType);
        if (request.method !== 'GET') { response.end(); return; }
        if (file.mediaType === 'text/html') {
          const event = JSON.stringify({ type: 'scout.preview.route', route: target }).replace(/</g, '\\u003c');
          const reportRoute = '<script>if(parent!==window)parent.postMessage(' + event + ',' + JSON.stringify(this.parentOrigin) + ')</script>';
          response.end(file.bytes.toString('utf8') + reportRoute);
        } else {
          response.end(file.bytes);
        }
      } catch (error) {
        response.writeHead(error instanceof ScoutError && error.code === 'WRITE_CONFLICT' ? 410 : 404).end();
      }
    });
    await new Promise<void>((resolve, reject) => {
      server.once('error', reject);
      server.listen(0, '127.0.0.1', () => resolve());
    });
    const address = server.address();
    if (!address || typeof address === 'string') { server.close(); throw new Error('Preview address unavailable.'); }
    const grants = this.active.get(selection.id) ?? new Set<Grant>();
    const origin = 'http://127.0.0.1:' + address.port;
    const timeout = setTimeout(() => grant.close(), 10 * 60_000);
    const grant: Grant = {
      url: origin + '/.preview/' + token,
      origin,
      close: () => {
        clearTimeout(timeout);
        server.close();
        server.closeAllConnections();
        grants.delete(grant);
        if (!grants.size && this.active.get(selection.id) === grants) this.active.delete(selection.id);
      }
    };
    grants.add(grant);
    this.active.set(selection.id, grants);
    return { url: grant.url, origin, kind: preview.kind, target: preview.target, destination };
  }

  hasGrant(url: string) {
    return [...this.active.values()].some(grants => [...grants].some(grant => grant.url === url));
  }

  revoke(url: string) {
    for (const grants of this.active.values()) {
      for (const grant of grants) if (grant.url === url) grant.close();
    }
  }

  close(id?: string) {
    for (const [designId, grants] of this.active) {
      if (!id || designId === id) for (const grant of grants) grant.close();
    }
  }

  closeGrant(id: string, origin: string) {
    for (const grant of this.active.get(id) ?? []) if (grant.origin === origin) grant.close();
  }
}
