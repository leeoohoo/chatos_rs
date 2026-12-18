import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile, readdir } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { readRuntimeContext } from '../dist/runtime-context.mjs';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');

test('runtime context uses only Host-injected identity and never returns paths', () => {
  assert.deepEqual(readRuntimeContext({}), { kind:'device', workspaceBound:false });
  const context = readRuntimeContext({ CHATOS_CONTEXT_SCOPE:'project', CHATOS_PROJECT_ID:'p1', CHATOS_PROJECT_NAME:'Site', CHATOS_WORKSPACE_ID:'w1', CHATOS_WORKSPACE:'/workspace/site', CHATOS_CONTEXT_SCOPE_ID:'secret', CHATOS_PLUGIN_DATA_DIR:'/secret/path' });
  assert.deepEqual(context, { kind:'project', projectId:'p1', projectName:'Site', workspaceId:'w1', workspaceBound:true, projectToolsRoot:'.' });
  assert.equal(JSON.stringify(context).includes('/secret'), false);
});

test('manifest declares project runtime scope and isolated plugin storage', async () => {
  const manifest = JSON.parse(await readFile(path.join(root, 'chatos.plugin.json'), 'utf8'));
  assert.equal(manifest.runtimeContext.scope, 'project');
  assert.deepEqual(manifest.runtimeContext.optional, ['project.id']);
  assert.equal(manifest.runtimeContext.storageIsolation, 'plugin');
  assert.equal(manifest.runtimeContext.missingContext, 'device');
  assert.equal(manifest.permissions.length, 1);
  assert.deepEqual(manifest.ui[0].bridgeCapabilities, ['host.context.read']);
});

test('skill references exist and entrypoint routes progressively', async () => {
  const skillRoot = path.join(root, 'skills/web-design-scout');
  const skill = await readFile(path.join(skillRoot, 'SKILL.md'), 'utf8');
  const refs = ['tool-contracts.md','source-selection.md','source-discovery.md','design-synthesis.md','page-planning.md','svg-delivery.md','static-site-delivery.md','visual-verification.md','design-quality.md','result-reuse.md','licensing.md'];
  const names = await readdir(path.join(skillRoot, 'references'));
  for (const name of refs) { assert.equal(names.includes(name), true); assert.match(skill, new RegExp(name.replace('.', '\\.'))); }
  assert.match(skill, /Do not load every reference file/);
  assert.match(skill, /Never ask the user for a result-library URL/);
});

test('catalog contains exactly 60 unique release-reviewed sources', async () => {
  const names = (await readdir(path.join(root, 'catalog'))).filter(name => name.endsWith('.json'));
  const sources = (await Promise.all(names.map(async name => JSON.parse(await readFile(path.join(root, 'catalog', name), 'utf8'))))).flat();
  assert.equal(sources.length, 60);
  assert.equal(new Set(sources.map(source => source.id)).size, sources.length);
  assert.equal(new Set(sources.map(source => source.url)).size, sources.length);
  assert.equal(sources.every(source => typeof source.verifiedAt === 'string' && Number.isFinite(Date.parse(source.verifiedAt))), true);
  assert.equal(sources.every(source => source.visibility !== 'unknown'), true);
});
