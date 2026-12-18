import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { SourceRepository } from '../dist/source-repository.mjs';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const source = { url:'https://example.com/gallery?utm_source=test', title:'Example Gallery', description:'Editorial pages', kind:'showcase', tags:['Editorial','Landing'], industries:['media'], languages:['en'], visibility:'preview', accessNote:'Preview is public.', usage:'inspiration-only' };

async function fixture(t) {
  const dataRoot = await mkdtemp(path.join(os.tmpdir(), 'design-scout-'));
  t.after(() => rm(dataRoot, { recursive:true, force:true }));
  const repository = new SourceRepository({ dataRoot, packageRoot:root, now:() => new Date('2026-11-30T12:00:00.000Z') });
  await repository.initialize();
  return { repository, dataRoot };
}

test('loads 60 unique release-reviewed builtins', async t => {
  const { repository } = await fixture(t);
  const snapshot = await repository.snapshot();
  assert.equal(snapshot.sources.length, 60);
  assert.equal(new Set(snapshot.sources.map(item => item.id)).size, 60);
  assert.equal(snapshot.sources.every(item => item.origin === 'builtin'), true);
  assert.equal(snapshot.sources.every(item => item.verifiedAt !== undefined), true);
  const settingsView = await repository.listForSettings();
  assert.equal(settingsView.stats.staleVerification, 0);
});

test('creates, normalizes, deduplicates, toggles, and deletes a custom source', async t => {
  const { repository } = await fixture(t);
  const created = await repository.createSource(source, 'user');
  assert.equal(created.operation, 'created');
  assert.equal(created.source.url, 'https://example.com/gallery');
  const duplicate = await repository.createSource({ ...source, url:'https://EXAMPLE.com/gallery/' }, 'user');
  assert.equal(duplicate.operation, 'existing');
  assert.equal(duplicate.storeRevision, 1);
  const disabled = await repository.setEnabled(created.source.id, false);
  assert.equal(disabled.operation, 'disabled');
  const deleted = await repository.deleteSource(created.source.id, disabled.source.updatedAt);
  assert.equal(deleted.operation, 'deleted');
  assert.equal(deleted.storeRevision, 3);
});

test('model create rejects persistence and context fields', async t => {
  const { repository } = await fixture(t);
  await assert.rejects(() => repository.createSource({ ...source, origin:'ai' }, 'ai'), /unknown field origin/);
  await assert.rejects(() => repository.createSource({ ...source, projectId:'p1' }, 'ai'), /unknown field projectId/);
});

test('adjusts a future AI verification time and reports it', async t => {
  const { repository } = await fixture(t);
  const result = await repository.createSource({ ...source, verifiedAt:'2026-12-02T00:00:00.000Z' }, 'ai');
  assert.equal(result.source.verifiedAt, '2026-11-30T12:00:00.000Z');
  assert.deepEqual(result.warnings.map(item => item.code), ['VERIFICATION_TIME_ADJUSTED']);
});

test('short query tokens use word boundaries', async t => {
  const { repository } = await fixture(t);
  const result = await repository.search({ query:'AI', limit:20 });
  assert.equal(result.sources.some(item => item.id === 'builtin:hyperui'), false);
});

test('recovers the latest valid backup without silently clearing data', async t => {
  const { repository, dataRoot } = await fixture(t);
  const created = await repository.createSource(source, 'user');
  await repository.setEnabled(created.source.id, false);
  await writeFile(path.join(dataRoot, 'store.v1.json'), '{broken', 'utf8');
  const recovered = await repository.snapshot();
  assert.equal(recovered.recoveredFromBackup, true);
  assert.equal(recovered.storeRevision, 1);
  assert.equal(recovered.sources.some(item => item.id === created.source.id), true);
  assert.match(await readFile(path.join(dataRoot, 'store.v1.json'), 'utf8'), /schemaVersion/);
});

test('builtin identity is immutable but enabled state is locally overridden', async t => {
  const { repository } = await fixture(t);
  const item = (await repository.snapshot()).sources[0];
  await assert.rejects(() => repository.updateSource(item.id, item.updatedAt, { title:'Changed' }), /read-only/);
  const result = await repository.setEnabled(item.id, false);
  assert.equal(result.source.enabled, false);
  assert.equal((await repository.snapshot()).sources.find(source => source.id === item.id).enabled, false);
});

test('settings source patch is one atomic revision and enforces expectedUpdatedAt', async t => {
  const { repository } = await fixture(t);
  const created = await repository.createSource(source, 'user');
  const updated = await repository.updateSourceFromSettings(created.source.id, created.source.updatedAt, { description:'Revised', enabled:false });
  assert.equal(updated.storeRevision, 2);
  assert.equal(updated.source.description, 'Revised');
  assert.equal(updated.source.enabled, false);
  await assert.rejects(() => repository.updateSourceFromSettings(created.source.id, created.source.updatedAt, { enabled:true }), /changed after it was read/);
});

test('serializes concurrent writes without losing sources', async t => {
  const { repository } = await fixture(t);
  await Promise.all(Array.from({ length:8 }, (_, index) => repository.createSource({ ...source, url:`https://example.com/gallery-${index}`, title:`Source ${index}` }, 'user')));
  const snapshot = await repository.snapshot();
  assert.equal(snapshot.storeRevision, 8);
  assert.equal(snapshot.sources.filter(item => item.origin === 'user').length, 8);
});

test('weak category matches do not dilute the brief and discovery respects preferences', async t => {
  const { repository } = await fixture(t);
  for (const query of ['immersive nature storytelling illustration','immersive showcase architecture',
    'coffee brand landing','luxury hotel landing','东方奇幻 漂流瓶 插画','social app']) {
    const result = await repository.search({ query });
    assert.deepEqual(result.sources, []);
    assert.equal(result.coverage.status, 'weak');
    assert.ok(result.coverage.browserQueries.length);
    assert.deepEqual((await repository.listForSettings({query})).sources, []);
  }
  await repository.updateSettings(0, { allowAiDiscovery: false });
  const offline = await repository.search({query:'沉浸式插画'});
  assert.equal(offline.coverage.browserQueries, undefined);
  assert.match(offline.coverage.next,/disabled/);
});

test('Chinese brief, hyphens, custom case studies and gaps retain meaningful terms', async t => {
  const { repository } = await fixture(t);
  for (const query of ['开发者工具','developer-tools']) {
    assert.equal((await repository.search({query})).sources[0].title, 'Primer');
  }
  assert.ok((await repository.search({ query: '组件库' })).sources.length > 0);
  const {source: saved} = await repository.createSource({...source, title:'Forest scenes',
    description:'Immersive nature storytelling', tags:['illustration','social','消息双栏']}, 'user');
  for (const query of ['沉浸式自然叙事插画','immersive nature storytelling illustration','社交','消息']) {
    const result = await repository.search({ query });
    assert.equal(result.sources[0]?.id, saved.id, query);
  }
  const partial = await repository.search({query:'immersive nature cinema'});
  assert.equal(partial.coverage.status,'partial');
  assert.deepEqual(partial.coverage.missing,['cinema']);
  await repository.setEnabled(saved.id, false);
  assert.equal((await repository.search({query:'immersive nature storytelling illustration'})).totalMatched, 0);
});
