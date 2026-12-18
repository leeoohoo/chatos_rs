import { changedCells, emptyDocument, reviewValue, sameComposition, visualReport, visualSample, type Review, type VisualSample, type Finding } from './visual-review.js';
import { createHash, randomUUID } from 'node:crypto';
import { access, mkdir, open, readFile, readdir, rename, unlink } from 'node:fs/promises';
import path from 'node:path';
import lockfile from 'proper-lockfile';
import { ScoutError, type ScoutErrorCode } from './errors.js';
import { objectValue, optionalString, rejectUnknown, stringValue } from './source-schema.js';

const maxFileBytes = 1_000_000;
const maxFiles = 400;
const maxDesignBytes = 50_000_000;
const maxDesigns = 100;
const maxBatchBytes = 5_000_000;

export const mediaTypes: Record<string, string> = {
  '.html': 'text/html', '.css': 'text/css', '.js': 'text/javascript', '.mjs': 'text/javascript',
  '.json': 'application/json', '.svg': 'image/svg+xml', '.png': 'image/png', '.jpg': 'image/jpeg',
  '.jpeg': 'image/jpeg', '.webp': 'image/webp', '.gif': 'image/gif', '.avif': 'image/avif',
  '.ico': 'image/x-icon', '.woff2': 'font/woff2', '.woff': 'font/woff'
};
const textExtensions = new Set(['.html', '.css', '.js', '.mjs', '.json', '.svg']);

export type DesignKind = 'svg' | 'static-site';
export type Version = 'draft' | 'delivered';
export type Viewport = 'desktop' | 'mobile';
type BlobEntry = { hash: string; bytes: number };
type Board = BlobEntry & { id: string; title: string; variant?: string; group?: string };
type DesignFile = BlobEntry & { path: string };
type Evidence = { target: string; viewport: Viewport; visual?: VisualSample; changedCells?: number };
type Direction = { name: string; focus: string; image?: BlobEntry };
type Candidate = Direction & { version: Pick<Revision, 'boards' | 'files' | 'entry' | 'evidence'> };
type Revision = {
  id: string;
  boards: Board[];
  files: DesignFile[];
  entry: string;
  evidence: Evidence[];
  candidates?: Candidate[];
  motionRequired?: boolean;
  direction?: { options: Direction[]; chosen: string; reason: string };
  review?: Review;
};
export type Design = {
  id: string;
  title: string;
  summary?: string;
  kind: DesignKind;
  changedAt: string;
  draft?: Revision;
  delivered?: Revision;
};
export type Selection = { id: string; revision: string; version: Version; target?: string };
type Index = { schema: 2; designs: Design[] };

function fail(code: ScoutErrorCode, message: string): never {
  throw new ScoutError(code, message);
}

function normalized(text: string): string {
  return text.normalize('NFC').toLowerCase();
}

export function designKind(value: unknown): DesignKind {
  if (value !== 'svg' && value !== 'static-site') fail('INVALID_ARGUMENT', 'kind must be svg or static-site.');
  return value;
}

export function versionValue(value: unknown): Version {
  if (value !== 'draft' && value !== 'delivered') fail('INVALID_ARGUMENT', 'version must be draft or delivered.');
  return value;
}

export function assetPath(value: unknown): string {
  const name = stringValue(value, 'path', 1, 512).normalize('NFC');
  const parts = name.split('/');
  if (parts.some(part => !part || part === '.' || part === '..' || part.startsWith('.') || part !== part.trim())
    || /[\\:%?#\x00-\x1f\x7f]/.test(name) || !Object.hasOwn(mediaTypes, path.extname(name).toLowerCase())) {
    fail('INVALID_PATH', 'Use a supported file path relative to the site root.');
  }
  return name;
}

function body(value: unknown, field: string): string {
  if (typeof value !== 'string' || !value.trim() || Buffer.byteLength(value) > maxFileBytes) {
    fail('INVALID_CONTENT', field + ' must be nonempty UTF-8 text up to 1 MB.');
  }
  return value;
}

function svgBounds(source: string) {
  const root = /^(?:<\?xml[^>]*\?>\s*)?<svg\b([^>]*)>/i.exec(source);
  const viewBox = root?.[1]?.match(/\bviewBox\s*=\s*["']([^"']+)["']/i)?.[1];
  const bounds = viewBox?.trim().split(/[\s,]+/).map(Number);
  return { root, bounds };
}

function svgContent(value: unknown): string {
  const source = body(value, 'svg').trim();
  const { root, bounds } = svgBounds(source);
  if (!root || !bounds || bounds.length !== 4 || !bounds.every(Number.isFinite)
    || bounds[2]! <= 0 || bounds[3]! <= 0 || !(/<\/svg>\s*$/i.test(source) || root[0].endsWith('/>'))
    || /<!DOCTYPE|<!ENTITY|<script\b|<foreignObject\b|\son\w+\s*=/i.test(source)
    || /\b(?:href|src)\s*=\s*["'](?!#|data:image\/(?:png|jpeg|webp|gif);base64,)/i.test(source)) {
    fail('INVALID_SVG', 'Use a self-contained SVG with a positive viewBox and safe local content.');
  }
  return source;
}

function revision(): Revision {
  return { id: randomUUID(), boards: [], files: [], entry: 'index.html', evidence: [] };
}

function currentDirectionSaved(draft: Revision) {
  const current = JSON.stringify([draft.files, draft.boards, draft.entry]);
  return draft.candidates?.some(({ version }) =>
    current === JSON.stringify([version.files, version.boards, version.entry])) ?? false;
}

function chooseVersion(item: Design, version?: Version): Version {
  return version ?? (item.delivered ? 'delivered' : 'draft');
}

function info(item: Design, version = chooseVersion(item)) {
  const snapshot = item[version];
  return {
    title: item.title, summary: item.summary, kind: item.kind, changedAt: item.changedAt,
    state: item.draft && item.delivered ? 'draft-and-delivered' : item.draft ? 'draft' : 'delivered',
    version,
    ...(snapshot?.motionRequired && { motionRequired: true }),
    ...(snapshot?.candidates && { exploring: snapshot.candidates.map(({ name, focus, image }) => ({ name, focus, screenshot: !!image })) }),
    ...(snapshot?.direction && { direction: { ...snapshot.direction,
      options: snapshot.direction.options.map(({ name, focus }) => ({ name, focus })) } }),
    ...(item.kind === 'svg'
      ? { boards: snapshot?.boards.map(({ title, variant, group }) => ({ title, variant, group })) ?? [] }
      : { entry: snapshot?.entry, routes: (snapshot?.files ?? []).filter(file => /\.html$/i.test(file.path)).map(file => file.path) })
  };
}

export class DesignLibrary {
  readonly root: string;
  readonly indexPath: string;
  private queue = Promise.resolve();

  constructor(dataRoot: string, private readonly projectId?: string) {
    this.root = path.join(dataRoot, 'results-v2', createHash('sha256').update(projectId ?? '').digest('hex'));
    this.indexPath = path.join(this.root, 'index.json');
  }

  private requireProject() {
    if (!this.projectId) fail('PROJECT_REQUIRED', 'Open the design library in a project first.');
  }

  private async index(): Promise<Index> {
    this.requireProject();
    let source: string;
    try { source = await readFile(this.indexPath, 'utf8'); }
    catch (error) {
      if ((error as NodeJS.ErrnoException).code === 'ENOENT') return { schema: 2, designs: [] };
      throw error;
    }
    try {
      const index = JSON.parse(source) as Index;
      if (index.schema === 2 && Array.isArray(index.designs)) return index;
    } catch { /* A damaged index must never be replaced with an empty one. */ }
    return fail('STORE_CORRUPT', 'The design library index cannot be read.');
  }

  private async mutate<T>(update: (index: Index) => Promise<T> | T): Promise<T> {
    this.requireProject();
    const work = this.queue.then(async () => {
      await mkdir(path.join(this.root, 'blobs'), { recursive: true, mode: 0o700 });
      const release = await lockfile.lock(this.root, { retries: { retries: 6, minTimeout: 30 } }).catch(() =>
        fail('STORE_BUSY', 'The current project design library is busy. Try again.'));
      try {
        const index = await this.index();
        const result = await update(index);
        await this.atomicWrite(this.indexPath, JSON.stringify(index));
        // Only collect blobs after the new index is visible to readers.
        await this.collect(index).catch(() => undefined);
        return result;
      } finally {
        await release().catch(() => undefined);
      }
    });
    this.queue = work.then(() => undefined, () => undefined);
    return work;
  }

  private async collect(index: Index) {
    const used = new Set(index.designs.flatMap(item => [item.draft, item.delivered].flatMap(snapshot =>
      [...(snapshot?.boards ?? []), ...(snapshot?.files ?? []),
        ...(snapshot?.candidates ?? []).flatMap(c => [...c.version.boards, ...c.version.files]),
        ...(snapshot?.candidates ?? snapshot?.direction?.options ?? []).flatMap(c => c.image ? [c.image] : [])].map(file => file.hash))));
    const directory = path.join(this.root, 'blobs');
    for (const file of await readdir(directory)) {
      if (/^[a-f0-9]{64}$/.test(file) && !used.has(file)) await unlink(path.join(directory, file));
    }
  }

  private location(hash: string) {
    if (!/^[a-f0-9]{64}$/.test(hash)) fail('STORE_CORRUPT', 'Invalid design blob.');
    return path.join(this.root, 'blobs', hash);
  }

  private async readBlob(file: BlobEntry) {
    try { return await readFile(this.location(file.hash)); }
    catch (error) {
      if ((error as NodeJS.ErrnoException).code === 'ENOENT') {
        fail('WRITE_CONFLICT', 'This design changed while reading. Select the current version.');
      }
      throw error;
    }
  }

  private async store(content: Buffer): Promise<BlobEntry> {
    const hash = createHash('sha256').update(content).digest('hex');
    const location = this.location(hash);
    try { await access(location); }
    catch (error) {
      if ((error as NodeJS.ErrnoException).code !== 'ENOENT') throw error;
      await this.atomicWrite(location, content);
    }
    return { hash, bytes: content.length };
  }

  private async atomicWrite(destination: string, bytes: string | Buffer) {
    const temporary = destination + '.' + randomUUID() + '.tmp';
    const file = await open(temporary, 'wx', 0o600);
    try {
      try { await file.writeFile(bytes); await file.sync(); } finally { await file.close(); }
      await rename(temporary, destination);
    } catch (error) {
      await unlink(temporary).catch(() => undefined);
      throw error;
    }
  }

  private find(index: Index, id: string): Design {
    return index.designs.find(item => item.id === id) ?? fail('RESULT_NOT_FOUND', 'This design is no longer available.');
  }

  private snapshot(item: Design, selection: Selection): Revision {
    const current = item[selection.version];
    if (!current || current.id !== selection.revision) fail('WRITE_CONFLICT', 'This version changed. Select it again.');
    return current;
  }

  private async selected(selection: Selection) {
    const item = this.find(await this.index(), selection.id);
    return { item, snapshot: this.snapshot(item, selection) };
  }

  private binding(item: Design, version: Version, target?: string): Selection {
    const snapshot = item[version] ?? fail('RESULT_NOT_FOUND', 'This version does not exist.');
    return { id: item.id, revision: snapshot.id, version, target };
  }

  async validateSelection(selection: Selection) {
    const { item, snapshot } = await this.selected(selection);
    const target = selection.target;
    if (target && !(item.kind === 'svg' ? snapshot.boards.some(board => board.id === target)
      : snapshot.files.some(file => file.path === target && /\.html$/i.test(file.path)))) {
      fail('INVALID_TARGET', 'This page is no longer part of the selected design.');
    }
    const board = item.kind === 'svg' ? snapshot.boards.find(board => board.id === target) : undefined;
    return { kind: item.kind, title: item.title,
      targetLabel: board ? [board.title, board.variant].filter(Boolean).join(' · ') : target };
  }

  async describeSelection(selection: Selection) {
    const { item, snapshot } = await this.selected(selection);
    const board = snapshot.boards.find(board => board.id === selection.target);
    const target = item.kind === 'svg'
      ? board && { title: board.title, variant: board.variant }
      : snapshot.files.some(file => file.path === selection.target) ? { route: selection.target } : undefined;
    return { binding: { ...selection, target: target ? selection.target : undefined }, design: info(item, selection.version), target };
  }

  async list(query = '', kind?: DesignKind): Promise<Design[]> {
    const needle = normalized(query.trim());
    return (await this.index()).designs.filter(item => (!kind || item.kind === kind)
      && [item.title, item.summary ?? '', ...[item.draft, item.delivered].flatMap(snapshot =>
        [...(snapshot?.boards ?? []).map(board => board.title), ...(snapshot?.files ?? []).map(file => file.path)])]
        .some(value => normalized(value).includes(needle))).sort((a, b) => b.changedAt.localeCompare(a.changedAt));
  }

  async select(options: { id?: string; title?: string; kind?: DesignKind; version?: Version; target?: string }) {
    const index = await this.index();
    const matches = options.id ? [this.find(index, options.id)] : index.designs.filter(item =>
      normalized(item.title) === normalized(options.title ?? '') && (!options.kind || item.kind === options.kind));
    if (matches.length !== 1) fail(matches.length ? 'AMBIGUOUS_DESIGN' : 'RESULT_NOT_FOUND',
      matches.length ? 'Specify a design type or select the result in the app.' : 'No design matches that name.');
    const item = matches[0]!;
    const version = chooseVersion(item, options.version);
    const binding = this.binding(item, version, options.target);
    return this.describeSelection(binding);
  }

  async create(value: unknown) {
    const input = objectValue(value, 'design');
    rejectUnknown(input, ['title', 'kind', 'summary', 'directionMode', 'motionRequired'], 'design');
    const title = stringValue(input.title, 'title', 1, 160);
    const kind = designKind(input.kind);
    const summary = optionalString(input.summary, 'summary', 500);
    if (input.motionRequired !== undefined && typeof input.motionRequired !== 'boolean') fail('INVALID_ARGUMENT', 'Invalid motion requirement.');
    if (input.directionMode !== undefined && input.directionMode !== 'explore' && input.directionMode !== 'specified') {
      fail('INVALID_ARGUMENT', 'Use explore or specified for directionMode.');
    }
    return this.mutate(index => {
      if (index.designs.some(item => item.kind === kind && normalized(item.title) === normalized(title))) {
        fail('DUPLICATE_DESIGN', 'A design of this type already has that title.');
      }
      if (index.designs.length >= maxDesigns) fail('RESULT_LIMIT_EXCEEDED', 'This project already contains 100 designs.');
      const item: Design = { id: randomUUID(), title, kind, summary, changedAt: new Date().toISOString(), draft: revision() };
      if (input.motionRequired) item.draft!.motionRequired = true;
      if (input.directionMode === 'explore') item.draft!.candidates = [];
      index.designs.push(item);
      return { binding: this.binding(item, 'draft'), design: info(item, 'draft') };
    });
  }

  async startEdit(selection: Selection) {
    return this.mutate(index => {
      const item = this.find(index, selection.id);
      const source = this.snapshot(item, selection);
      if (!item.draft) item.draft = { ...source, id: randomUUID(), review: undefined };
      return { binding: this.binding(item, 'draft', selection.target), design: info(item, 'draft') };
    });
  }

  private async edit<T extends Record<string, unknown>>(selection: Selection, kind: DesignKind,
    apply: (item: Design, snapshot: Revision) => Promise<T> | T) {
    if (selection.version !== 'draft') fail('DRAFT_REQUIRED', 'Open the design draft before editing.');
    return this.mutate(async index => {
      const item = this.find(index, selection.id);
      if (item.kind !== kind) fail('WRONG_KIND', 'This operation is for a different design type.');
      const snapshot = this.snapshot(item, selection);
      const result = await apply(item, snapshot);
      delete snapshot.review;
      if (snapshot.candidates && snapshot.boards.length + snapshot.files.filter(f => /\.html$/i.test(f.path)).length > 1) {
        fail('INVALID_ARGUMENT', 'Explore one screen at a time. Save and choose a direction before adding more pages.');
      }
      if (snapshot.files.length + snapshot.boards.length > maxFiles
        || [...snapshot.boards, ...snapshot.files].reduce((size, entry) => size + entry.bytes, 0) > maxDesignBytes) {
        fail('RESULT_TOO_LARGE', 'A design can contain up to 400 files and 50 MB.');
      }
      snapshot.id = randomUUID();
      item.changedAt = new Date().toISOString();
      return { ...result, binding: this.binding(item, 'draft', selection.target), design: info(item, 'draft') };
    });
  }

  private board(snapshot: Revision, target: string | undefined, title?: string, variant?: string): Board {
    const boards = title ? snapshot.boards.filter(board => normalized(board.title) === normalized(title)
      && (!variant || normalized(board.variant ?? '') === normalized(variant)))
      : snapshot.boards.filter(board => board.id === target);
    if (boards.length !== 1) fail(boards.length ? 'AMBIGUOUS_BOARD' : 'BOARD_NOT_FOUND', 'Select one board by title and variant.');
    return boards[0]!;
  }

  async readSvg(selection: Selection, title?: string, variant?: string) {
    const { item, snapshot } = await this.selected(selection);
    if (item.kind !== 'svg') fail('WRONG_KIND', 'Select an SVG design.');
    const board = this.board(snapshot, selection.target, title, variant);
    const svg = (await this.readBlob(board)).toString('utf8');
    const { bounds } = svgBounds(svg);
    return { title: board.title, variant: board.variant, group: board.group,
      width: bounds?.[2], height: bounds?.[3], svg };
  }

  async saveSvg(selection: Selection, value: unknown) {
    const input = objectValue(value, 'board');
    rejectUnknown(input, ['title', 'variant', 'group', 'svg', 'mode'], 'board');
    const title = optionalString(input.title, 'title', 160);
    const variant = optionalString(input.variant, 'variant', 80);
    const group = optionalString(input.group, 'group', 160);
    const content = svgContent(input.svg);
    const mode = input.mode;
    if (mode !== 'add' && mode !== 'replace') fail('INVALID_ARGUMENT', 'mode must be add or replace.');
    let target: string | undefined;
    const saved = await this.edit(selection, 'svg', async (_item, snapshot) => {
      const prior = mode === 'replace' ? this.board(snapshot, selection.target, title, variant) : undefined;
      if (!prior && !title) fail('INVALID_ARGUMENT', 'A new board needs a title.');
      if (!prior && snapshot.boards.some(board => normalized(board.title) === normalized(title!)
        && normalized(board.variant ?? '') === normalized(variant ?? ''))) fail('DUPLICATE_BOARD', 'That board and variant already exist.');
      const board = { id: prior?.id ?? randomUUID(), title: prior?.title ?? title!, variant: prior?.variant ?? variant,
        group: group ?? prior?.group, ...await this.store(Buffer.from(content)) };
      target = board.id;
      snapshot.boards = prior ? snapshot.boards.map(value => value.id === prior.id ? board : value) : [...snapshot.boards, board];
      if (prior?.hash !== board.hash) snapshot.evidence = snapshot.evidence.filter(entry => entry.target !== board.id);
      return { board: { title: board.title, variant: board.variant } };
    });
    return { ...saved, binding: { ...saved.binding, target } };
  }

  async listSiteFiles(selection: Selection, prefix?: string, offset = 0, limit = 80) {
    const { item, snapshot } = await this.selected(selection);
    if (item.kind !== 'static-site') fail('WRONG_KIND', 'Select a static site.');
    const files = snapshot.files.filter(file => !prefix || file.path.startsWith(prefix));
    const nextOffset = offset + limit < files.length ? offset + limit : undefined;
    return { ...info(item, selection.version), selectedRoute: selection.target, totalFiles: files.length, nextOffset,
      files: files.slice(offset, offset + limit)
      .map(file => ({ path: file.path, bytes: file.bytes, mediaType: mediaTypes[path.extname(file.path).toLowerCase()] })) };
  }

  async openFile(selection: Selection, requested: string): Promise<{ bytes: Buffer; mediaType: string }> {
    const { item, snapshot } = await this.selected(selection);
    if (item.kind === 'svg') {
      const board = snapshot.boards.find(board => board.id === requested) ?? fail('BOARD_NOT_FOUND', 'Board not found.');
      return { bytes: await this.readBlob(board), mediaType: mediaTypes['.svg']! };
    }
    const name = assetPath(requested);
    const file = snapshot.files.find(file => file.path === name) ?? fail('FILE_NOT_FOUND', 'Site file not found.');
    return { bytes: await this.readBlob(file), mediaType: mediaTypes[path.extname(name).toLowerCase()]! };
  }

  async readSiteFile(selection: Selection, requested: unknown) {
    const name = assetPath(requested);
    const file = await this.openFile(selection, name);
    return { path: name, mediaType: file.mediaType, size: file.bytes.length,
      ...(textExtensions.has(path.extname(name).toLowerCase()) ? { text: file.bytes.toString('utf8') } : {}),
      ...(['image/png', 'image/jpeg', 'image/webp'].includes(file.mediaType) ? { image: file.bytes } : {}) };
  }

  async checkArtworkTarget(selection: Selection, path: string) {
    const { item, snapshot } = await this.selected(selection);
    if (item.kind !== 'static-site') fail('WRONG_KIND', 'Select a static site for generated assets.');
    if (snapshot.files.some(file => normalized(file.path) === normalized(path))) {
      fail('DUPLICATE_FILE', 'Use a new image path.');
    }
    if (snapshot.files.length >= maxFiles || snapshot.files.reduce((total, file) => total + file.bytes, 0) > maxDesignBytes - maxFileBytes) {
      fail('RESULT_TOO_LARGE', 'Free one file slot and 1 MB of space before generating artwork.');
    }
  }

  async saveSiteFiles(selection: Selection, value: unknown, options: { allowBinary?: boolean; assets?: ReadonlyMap<string, string> } = {}) {
    const input = objectValue(value, 'files');
    rejectUnknown(input, ['changes', 'entry'], 'files');
    const changes = input.changes;
    if (!Array.isArray(changes) || changes.length < 1 || changes.length > 40) {
      fail('INVALID_ARGUMENT', 'Submit 1–40 file operations at a time.');
    }
    const entry = input.entry === undefined ? undefined : assetPath(input.entry);
    if (entry && !/\.html$/i.test(entry)) fail('INVALID_ARGUMENT', 'The entry must be an HTML file.');
    let batchBytes = 0;
    return this.edit(selection, 'static-site', async (_item, snapshot) => {
      const files = new Map(snapshot.files.map(file => [file.path, file]));
      const affected: string[] = [];
      for (const raw of changes) {
        const operation = objectValue(raw, 'change');
        const name = assetPath(operation.path);
        if (operation.op === 'write') {
          rejectUnknown(operation, ['op', 'path', 'text', 'attachment', ...(options.allowBinary ? ['base64'] : [])], 'write');
          const isText = textExtensions.has(path.extname(name).toLowerCase());
          const attachment = optionalString(operation.attachment, 'attachment', 256);
          if (attachment && (operation.text !== undefined || operation.base64 !== undefined)) {
            fail('INVALID_ARGUMENT', 'Use one source for each file.');
          }
          const encoded = attachment ? options.assets?.get(attachment) : operation.base64;
          if (attachment && !encoded) fail('INVALID_CONTENT', 'Attach this file to the current message or import it in the design library.');
          if (operation.base64 !== undefined && (!options.allowBinary || isText || operation.text !== undefined)) {
            fail('INVALID_CONTENT', 'Use text or a file selected through the Host.');
          }
          if (!isText && typeof encoded !== 'string') fail('INVALID_CONTENT', 'Select binary assets with the file picker or a message attachment.');
          const content = typeof encoded === 'string' ? Buffer.from(encoded, 'base64') : Buffer.from(body(operation.text, name));
          if (isText && typeof encoded === 'string') {
            try { body(new TextDecoder('utf-8', { fatal: true }).decode(content), name); }
            catch { fail('INVALID_CONTENT', 'Text attachments must contain nonempty UTF-8 text.'); }
          }
          batchBytes += content.length;
          if (!content.length || content.length > maxFileBytes || batchBytes > maxBatchBytes) fail('RESULT_TOO_LARGE', 'The file or batch exceeds its size limit.');
          files.set(name, { path: name, ...await this.store(content) });
        } else if (operation.op === 'move') {
          rejectUnknown(operation, ['op', 'path', 'to'], 'move');
          const to = assetPath(operation.to);
          const original = files.get(name) ?? fail('FILE_NOT_FOUND', 'Cannot move a missing file.');
          if (files.has(to)) fail('DUPLICATE_FILE', 'The destination already exists.');
          files.delete(name);
          files.set(to, { ...original, path: to });
          if (snapshot.entry === name && /\.html$/i.test(to)) snapshot.entry = to;
          affected.push(to);
        } else if (operation.op === 'remove') {
          rejectUnknown(operation, ['op', 'path'], 'remove');
          if (!files.delete(name)) fail('FILE_NOT_FOUND', 'Cannot remove a missing file.');
        } else {
          fail('INVALID_ARGUMENT', 'Unsupported file operation.');
        }
        affected.push(name);
      }
      if (new Set([...files.keys()].map(normalized)).size !== files.size) fail('DUPLICATE_FILE', 'File paths must be unique regardless of case.');
      snapshot.files = [...files.values()].sort((a, b) => a.path.localeCompare(b.path));
      snapshot.entry = entry ?? snapshot.entry;
      snapshot.evidence = [];
      return { affected, findings: await this.siteFindings(snapshot) };
    });
  }

  private async siteFindings(snapshot: Revision): Promise<Finding[]> {
    const present = new Set(snapshot.files.map(file => file.path));
    const findings: Finding[] = [];
    if (!present.has(snapshot.entry)) findings.push({ path: snapshot.entry, reason: 'Missing entry page.' });
    const checkReference = (from: string, reference: string) => {
      const trimmed = reference.trim();
      if (!trimmed || trimmed.startsWith('#') || /^(mailto:|tel:|data:)/i.test(trimmed)) return;
      try {
        const base = 'http://site.invalid/';
        const target = new URL(trimmed, base + from.split('/').map(encodeURIComponent).join('/'));
        if (target.origin !== 'http://site.invalid') return;
        const effective = siteRequestPath(target.pathname, snapshot.entry, present);
        if (!present.has(effective)) findings.push({ path: from, reason: 'Missing local resource: ' + trimmed.slice(0, 180) });
      } catch { findings.push({ path: from, reason: 'Invalid local reference: ' + trimmed.slice(0, 180) }); }
    };
    for (const file of snapshot.files) {
      const extension = path.extname(file.path).toLowerCase();
      if (extension !== '.html' && extension !== '.css') continue;
      const text = (await this.readBlob(file)).toString('utf8');
      if (extension === '.html') {
        if (emptyDocument(text, false)) findings.push({ path: file.path, reason: 'Empty HTML body.' });
        if (!/<html(?:\s|>)/i.test(text)) findings.push({ path: file.path, reason: 'Expected an HTML document.' });
        for (const match of text.matchAll(/\b(?:src|href)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'<>]+))/gi)) {
          checkReference(file.path, (match[1] ?? match[2] ?? match[3])!);
          if (findings.length >= 100) return findings;
        }
      }
      for (const match of text.matchAll(/\burl\(\s*["']?([^"')]+)["']?\s*\)/gi)) {
        checkReference(file.path, match[1]!);
        if (findings.length >= 100) return findings;
      }
    }
    return findings;
  }

  async preview(selection: Selection, title?: string, variant?: string, route?: string) {
    const { item, snapshot } = await this.selected(selection);
    const paths = snapshot.files.map(file => file.path);
    const target = item.kind === 'svg' ? this.board(snapshot, selection.target, title, variant).id
      : route !== undefined ? siteRequestPath(route.startsWith('/') ? route : '/' + route, snapshot.entry, new Set(paths))
        : selection.target ?? snapshot.entry;
    if (item.kind === 'static-site' && (!/\.html$/i.test(target) || !paths.includes(target))) fail('FILE_NOT_FOUND', 'The selected HTML page has not been saved.');
    return { kind: item.kind, target, entry: snapshot.entry, paths, binding: { ...selection, target } };
  }

  async recordRender(selection: Selection, target: string, viewport: Viewport, metrics?: unknown) {
    return this.mutate(index => {
      const item = this.find(index, selection.id);
      const snapshot = this.snapshot(item, selection);
      if (!(item.kind === 'svg' ? snapshot.boards.some(board => board.id === target)
        : /\.html$/i.test(target) && snapshot.files.some(file => file.path === target))) {
        fail('INVALID_TARGET', 'This render does not belong to the selected version.');
      }
      if (selection.version !== 'draft') fail('DRAFT_REQUIRED', 'Only a draft records new evidence.');
      const visual = visualSample(metrics);
      const previous = snapshot.evidence.findIndex(entry => entry.target === target && entry.viewport === viewport);
      if (previous >= 0) snapshot.evidence.splice(previous, 1);
      snapshot.evidence.push({ target, viewport, visual });
      if (snapshot.review?.pass) delete snapshot.review;
    });
  }

  async recordMotion(selection: Selection, target: string, viewport: Viewport, metrics: unknown) {
    const visual = visualSample(metrics);
    return this.mutate(index => {
      const snapshot = this.snapshot(this.find(index, selection.id), selection);
      const frame = snapshot.evidence.find(e => e.target === target && e.viewport === viewport);
      if (selection.version !== 'draft' || !visual || !frame?.visual) {
        fail('INVALID_TARGET', 'Open the draft at this viewport before checking motion.');
      }
      const delta = changedCells(Buffer.from(frame.visual.pixels, 'base64'), Buffer.from(visual.pixels, 'base64'));
      // A later quiet frame should not erase an observed transition.
      frame.changedCells = Math.max(frame.changedCells ?? 0, delta);
      if (snapshot.review?.pass) delete snapshot.review;
      return { changedCells: delta, sampleCells: 768 };
    });
  }

  private async checks(item: Design, snapshot: Revision, viewports: Viewport[]) {
    const findings = item.kind === 'static-site' ? await this.siteFindings(snapshot)
      : snapshot.boards.length ? [] : [{ path: '', reason: 'Save at least one board.' }];
    const missing = item.kind === 'svg'
      ? snapshot.boards.filter(board => !snapshot.evidence.some(seen => seen.target === board.id)).map(board => ({ panel: board.title, variant: board.variant }))
      : snapshot.files.filter(file => /\.html$/i.test(file.path)).flatMap(file =>
        viewports.filter(viewport => !snapshot.evidence.some(seen => seen.target === file.path && seen.viewport === viewport))
          .map(viewport => ({ path: file.path, viewport })));
    if (item.kind === 'svg') for (const board of snapshot.boards) {
      if (emptyDocument((await this.readBlob(board)).toString('utf8'), true)) {
        findings.push({ path: board.title, reason: 'Empty SVG board.' });
      }
    }
    const visual = visualReport(snapshot.evidence.map(({ target, viewport, visual }) => {
      const board = snapshot.boards.find(b => b.id === target);
      return { label: board ? [board.title, board.variant].filter(Boolean).join(' · ') : target, viewport, visual };
    }));
    findings.push(...visual.findings);
    const moving = snapshot.evidence.filter(e => e.visual && !e.visual.reducedMotion);
    if (snapshot.motionRequired && moving.length && !moving.some(e => e.changedCells)) {
      findings.push({ path: '', reason: moving.some(e => e.changedCells === 0)
        ? 'No visible change detected. Check at another time, trigger a transition or revise the motion.'
        : 'Motion requested. Inspect an open preview with waitMs (100–3000) and no scroll, optionally clicking a control.' });
    }
    const technicalReady = !findings.length && !missing.length;
    const review = snapshot.review;
    const next = snapshot.candidates ? 'Render and save 2–3 alternatives, then choose_direction.'
      : !technicalReady ? 'Resolve findings and render missing previews.'
      : !review ? 'Inspect the current images, then call review_design.'
      : !review.pass ? 'Revise the rejected draft and review it again.'
      : snapshot.motionRequired && !review.motion ? 'Compare two moments, test a transition and record motion in review_design.'
      : visual.similar.length && !review.similarityReason ? 'Explain intentional similarity or recompose the flagged pages.' : undefined;
    const motion = snapshot.evidence.filter(e => e.visual).map(e => ({
      page: snapshot.boards.find(b => b.id === e.target)?.title ?? e.target, viewport: e.viewport,
      animations: e.visual!.animations, reducedMotion: e.visual!.reducedMotion, changedCells: e.changedCells
    }));
    return { findings, missing, technicalReady, motion, similar: visual.similar, unmeasured: visual.unmeasured,
      review, next, ready: next === undefined };
  }

  async directionImage(selection: Selection, index: number) {
    const { snapshot } = await this.selected(selection);
    const direction = (snapshot.candidates ?? snapshot.direction?.options)?.[index];
    return this.readBlob(direction?.image ?? fail('FILE_NOT_FOUND', 'No direction screenshot.'));
  }

  async saveDirection(selection: Selection, value: unknown, screenshot?: unknown) {
    const input = objectValue(value);
    if (input.replace !== undefined && typeof input.replace !== 'boolean') fail('INVALID_ARGUMENT', 'replace must be boolean.');
    const name = stringValue(input.name, 'name', 1, 80);
    const focus = stringValue(input.focus, 'focus', 4, 500);
    return this.mutate(async index => {
      const item = this.find(index, selection.id);
      const draft = this.snapshot(item, selection);
      const options = draft.candidates;
      if (selection.version !== 'draft' || !options) fail('DRAFT_REQUIRED', 'Use a draft in exploration mode.');
      const prior = options.findIndex(c => normalized(c.name) === normalized(name));
      if (input.replace === true && prior >= 0) options.splice(prior, 1);
      else if (options.length >= 3 || prior >= 0 || input.replace === true) {
        fail('INVALID_ARGUMENT', 'Choose a unique name for each of up to three directions.');
      }
      const { boards, files, entry, evidence } = draft;
      const frame = evidence.at(-1);
      if (!frame || frame.target !== (item.kind === 'svg' ? boards[0]?.id : entry)) {
        fail('INVALID_CONTENT', 'Open a clean preview of the representative board or entry first.');
      }
      const issue = visualReport(evidence.map(e => ({ label: name, ...e }))).findings[0];
      if (issue) fail('INVALID_CONTENT', 'Resolve this visual issue and render again. ' + issue.reason);
      const source = boards[0] ?? files.find(f => f.path === entry)!;
      if (emptyDocument((await this.readBlob(source)).toString('utf8'), item.kind === 'svg')) {
        fail('INVALID_CONTENT', 'The representative page is empty.');
      }
      const comparisonViewport = options[0]?.version.evidence.at(-1)?.viewport;
      if (comparisonViewport && comparisonViewport !== frame.viewport) {
        fail('INVALID_CONTENT', 'Reopen this alternative at the same viewport as the other choices: ' + comparisonViewport + '.');
      }
      const rendered = frame.visual && Buffer.from(frame.visual.pixels, 'base64');
      if (options.some(c => (rendered && c.version.evidence.some(e =>
          e.viewport === frame.viewport && e.visual && sameComposition(rendered, Buffer.from(e.visual.pixels, 'base64'))))
        || (item.kind === 'svg' ? c.version.boards[0]!.hash === source.hash
          : JSON.stringify(c.version.files) === JSON.stringify(files)))) {
        fail('INVALID_CONTENT', 'This repeats a saved direction. Change the composition and render again.');
      }
      const bytes = typeof screenshot === 'string' && screenshot.length < 2_200_000
        ? Buffer.from(screenshot, 'base64') : undefined;
      const image = bytes && bytes[0] === 255 && bytes[1] === 216 ? await this.store(bytes) : undefined;
      options.push({ name, focus, image, version: { boards, files, entry, evidence } });
      draft.id = randomUUID();
      item.changedAt = new Date().toISOString();
      return { binding: this.binding(item, 'draft', selection.target), design: info(item, 'draft') };
    });
  }

  async chooseDirection(selection: Selection, value: unknown) {
    const input = objectValue(value);
    const name = stringValue(input.name, 'name', 1, 80);
    const reason = stringValue(input.reason, 'reason', 4, 600);
    return this.mutate(index => {
      const item = this.find(index, selection.id);
      const draft = this.snapshot(item, selection);
      const options = draft.candidates;
      const chosen = options?.find(c => c.name === name);
      if (selection.version !== 'draft' || !options || options.length < 2 || !chosen) {
        fail('INVALID_ARGUMENT', 'Save at least two directions and choose an exact name.');
      }
      if (!currentDirectionSaved(draft)) {
        fail('WRITE_CONFLICT', 'Save the current alternative before choosing.');
      }
      item.draft = { ...chosen.version, id: randomUUID(), motionRequired: draft.motionRequired,
        direction: { options: options.map(({ name, focus, image }) => ({ name, focus, image })), chosen: name, reason } };
      item.changedAt = new Date().toISOString();
      return { binding: this.binding(item, 'draft', item.draft.boards[0]?.id ?? item.draft.entry), design: info(item, 'draft') };
    });
  }

  async review(selection: Selection, value: unknown, viewports: Viewport[]) {
    if (selection.version !== 'draft') fail('DRAFT_REQUIRED', 'Only drafts can be reviewed.');
    const review = reviewValue(value);
    return this.mutate(async index => {
      const item = this.find(index, selection.id);
      const draft = this.snapshot(item, selection);
      const checks = await this.checks(item, draft, viewports);
      if (draft.candidates || !checks.technicalReady) return { ...checks, recorded: false, binding: selection };
      if (draft.review?.pass === false && review.pass) fail('INVALID_CONTENT', 'Revise the rejected design before passing it.');
      draft.review = review;
      draft.id = randomUUID();
      item.changedAt = new Date().toISOString();
      return { ...await this.checks(item, draft, viewports), recorded: true,
        binding: this.binding(item, 'draft', selection.target) };
    });
  }

  async check(selection: Selection, viewports: Viewport[]) {
    const { item, snapshot } = await this.selected(selection);
    return this.checks(item, snapshot, viewports);
  }

  async deliver(selection: Selection, viewports: Viewport[]) {
    if (selection.version !== 'draft') fail('DRAFT_REQUIRED', 'Select a draft to deliver.');
    return this.mutate(async index => {
      const item = this.find(index, selection.id);
      const snapshot = this.snapshot(item, selection);
      const checks = await this.checks(item, snapshot, viewports);
      if (!checks.ready) return { ...checks, delivered: false, binding: selection };
      item.delivered = snapshot;
      delete item.draft;
      item.changedAt = new Date().toISOString();
      return { ...checks, delivered: true, binding: this.binding(item, 'delivered', selection.target), design: info(item, 'delivered') };
    });
  }

  async delete(selection: Selection, scope: 'design' | 'draft' | 'board', title?: string, variant?: string) {
    return this.mutate(index => {
      const item = this.find(index, selection.id);
      const snapshot = this.snapshot(item, selection);
      if (scope === 'design' || (scope === 'draft' && !item.delivered && selection.version === 'draft')) {
        index.designs = index.designs.filter(record => record.id !== item.id);
        return { title: item.title, removed: 'design', remaining: 0 };
      }
      if (selection.version !== 'draft') fail('DRAFT_REQUIRED', 'Select the draft before removing it or a board.');
      if (scope === 'draft') {
        delete item.draft;
        return { title: item.title, removed: 'draft', binding: this.binding(item, 'delivered') };
      }
      if (item.kind !== 'svg') fail('WRONG_KIND', 'Remove site files in the site draft.');
      const board = this.board(snapshot, selection.target, title, variant);
      delete snapshot.review;
      snapshot.boards = snapshot.boards.filter(value => value.id !== board.id);
      snapshot.evidence = snapshot.evidence.filter(entry => entry.target !== board.id);
      snapshot.id = randomUUID();
      item.changedAt = new Date().toISOString();
      return { title: board.title, removed: 'board', remaining: snapshot.boards.length, binding: this.binding(item, 'draft') };
    });
  }

  workbenchView(item: Design) {
    // Archived candidate files and pixel samples stay in the library.
    const summary = (rev?: Revision) => rev && ({
      id: rev.id, boards: rev.boards, files: rev.files, entry: rev.entry, review: rev.review,
      direction: rev.direction && { ...rev.direction, options: rev.direction.options.map(({ name, focus, image }) => ({ name, focus, image: !!image })) },
      candidates: rev.candidates?.map(({ name, focus, image }) => ({ name, focus, image: !!image })),
      ...(rev.candidates && { currentSaved: currentDirectionSaved(rev) })
    });
    return { ...item, draft: summary(item.draft), delivered: summary(item.delivered) };
  }

  modelView(item: Design) { return info(item); }
}

export function siteRequestPath(pathname: string, entry: string, paths: Set<string> | ReadonlySet<string>): string {
  if (pathname === '/') return entry;
  const name = decodeURIComponent(pathname.replace(/^\//, '')).normalize('NFC');
  if (paths.has(name)) return name;
  if (name.endsWith('/')) return name + 'index.html';
  if (paths.has(name + '/index.html')) return name + '/index.html';
  return name;
}
