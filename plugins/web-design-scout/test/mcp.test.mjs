import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const key = 'chatos/designContext';

test('design tools accept business data and reserve identities for the Host side channel', async t => {
  const dataRoot = await mkdtemp(path.join(os.tmpdir(), 'scout-mcp-test-'));
  const client = new Client({ name: 'test-client', version: '1.0.0' });
  t.after(async () => { await client.close(); await rm(dataRoot, { recursive: true, force: true }); });
  await client.connect(new StdioClientTransport({
    command: process.execPath,
    args: [path.join(root, 'dist/mcp-server.mjs')],
    env: { ...process.env, WEB_DESIGN_SCOUT_DATA_DIR: dataRoot, CHATOS_PLUGIN_ROOT: root, CHATOS_CONTEXT_SCOPE: 'project',
      CHATOS_PROJECT_ID: 'private-project', CHATOS_WORKSPACE_ID: 'private-workspace', CHATOS_PROJECT_NAME: 'Site' }
  }));
  const listed = (await client.listTools()).tools;
  assert.ok(listed.some(tool => tool.name === 'design_scout_open_design_preview'));
  assert.ok(listed.some(tool => tool.name === 'design_scout_read_site_file'));
  assert.equal(listed.length, 24);
  for (const name of ['generate_artwork', 'critique_preview']) {
    const entry = listed.find(t => t.name === 'design_scout_' + name);
    assert.equal(entry._meta['chatos/effect'], 'billable');
    assert.equal(entry._meta['chatos/approvalMode'], 'per_call');
  }
  for (const tool of listed) {
    assert.deepEqual(tool._meta['chatos/skillGate'], { allOf: ['web-design-scout'] });
    assert.doesNotMatch(JSON.stringify(tool.inputSchema), /projectId|workspaceId|resultId|boardId|revisionId|previewId|base64|expectedHash/i);
  }

  const call = (name, args = {}, metadata) => client.callTool({
    name: 'design_scout_' + name, arguments: args, ...(metadata ? { _meta: { [key]: metadata } } : {})
  });
  assert.deepEqual((await call('list_designs')).structuredContent, { totalMatched: 0, designs: [] });
  const source = (await call('search_sources', { limit: 3 })).structuredContent;
  assert.equal(source.sources.length, 3);
  assert.equal(source.resultAccess.userProvidedUrlRequired, false);
  assert.deepEqual(source.runtimeContext, { kind: 'project', projectName: 'Site', workspaceBound: false });

  const start = await call('create_design', {title:'Artwork',kind:'static-site'}, {protocol:1});
  assert.deepEqual(start.structuredContent.design.exploring, []);
  const current = { protocol:1, selection:start._meta[key].selection };
  const art = {path:'art/moon.jpg',shape:'landscape',prompt:'Mountain pass at dawn, clear foreground'};
  assert.equal((await call('generate_artwork',art,current)).structuredContent.error.code,'HOST_UPGRADE_REQUIRED');
  current.media = true;
  assert.equal((await call('generate_artwork',{...art, path:'../a.jpg'},current)).isError,true);
  assert.equal((await call('generate_artwork',{...art, artwork:'inject'},current)).isError,true);
  assert.equal((await call('generate_artwork',art,current))._meta[key].media,'generate');
  const artwork = Buffer.from([255,216,255,217]).toString('base64');
  const completed = await call('generate_artwork',art,{...current,artwork});
  assert.equal(completed.isError,false);
  assert.doesNotMatch(JSON.stringify(completed.structuredContent), new RegExp(artwork));
  current.selection = completed._meta[key].selection;
  assert.equal((await call('generate_artwork',art,current)).structuredContent.error.code,'DUPLICATE_FILE');
  assert.equal((await call('read_site_file',{path:art.path},current)).content[1].data,artwork);
  assert.equal((await call('critique_preview',{brief:'Find any awkward cropping.'},current))._meta[key].media,'critique');

  const input = { title: 'New artwork', kind: 'svg' };
  assert.equal((await call('create_design', input)).structuredContent.error.code, 'HOST_UPGRADE_REQUIRED');
  assert.equal((await call('create_design', { ...input, projectId: 'other' }, { protocol: 1 })).structuredContent.error.code, 'INVALID_ARGUMENT');
  const created = await call('create_design', input, { protocol: 1 });
  const first = created._meta[key].selection;
  assert.doesNotMatch(JSON.stringify(created.structuredContent), new RegExp(first.id + '|' + first.revision + '|private-project'));
  const saved = await call('save_svg', {
    title: 'Cover', mode: 'add', svg: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 60 40"><text x="2" y="9">Cover</text></svg>'
  }, { protocol: 1, selection: first });
  assert.equal(saved.isError, false);
  const board = saved._meta[key].selection;
  assert.equal((await call('select_design', {}, { protocol: 1, selection: first })).structuredContent.error.code, 'WRITE_CONFLICT');
  const selected = await call('select_design', {}, { protocol: 1, selection: board });
  assert.deepEqual(selected.structuredContent.target, { title: 'Cover' });
  const read = await call('read_svg', {}, { protocol: 1, selection: board });
  assert.match(read.structuredContent.svg, /Cover/);
  assert.match(read.content[0].text, /Cover/);
  assert.equal(read.structuredContent.width, 60);
  assert.doesNotMatch(JSON.stringify(read.structuredContent), new RegExp(board.target));
  const preview = await call('open_design_preview', {}, { protocol: 1, selection: board });
  assert.deepEqual(preview.structuredContent, { type: 'svg' });
  assert.equal(preview._meta[key].render.target, board.target);
  assert.equal((await call('deliver_design', {}, { protocol: 1, selection: board })).structuredContent.delivered, false);
});
