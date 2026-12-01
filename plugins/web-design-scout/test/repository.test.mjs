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
