import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');

test('MCP exposes publishing first and publishes, lists, and reads independent project files', async t => {
  const dataRoot = await mkdtemp(path.join(os.tmpdir(), 'design-scout-mcp-'));
  const workspaceRoot = path.join(dataRoot, 'workspace');
  await mkdir(path.join(workspaceRoot, 'design'), { recursive:true });
  await writeFile(path.join(workspaceRoot, 'design/home.svg'), '<svg viewBox="0 0 100 100"><text x="10" y="20">Home</text></svg>');
  await writeFile(path.join(workspaceRoot, 'design/chat.svg'), '<svg viewBox="0 0 100 100"><text x="10" y="20">Chat</text></svg>');
  t.after(() => rm(dataRoot, { recursive:true, force:true }));
  const transport = new StdioClientTransport({
    command:process.execPath, args:[path.join(root, 'dist/mcp-server.mjs')],
    env:{ ...process.env, WEB_DESIGN_SCOUT_DATA_DIR:dataRoot, CHATOS_PLUGIN_ROOT:root, CHATOS_CONTEXT_SCOPE:'project', CHATOS_CONTEXT_SCOPE_ID:'scope-1', CHATOS_PROJECT_ID:'project-1', CHATOS_PROJECT_NAME:'Site', CHATOS_WORKSPACE_ID:'workspace-1', CHATOS_WORKSPACE:workspaceRoot }
  });
  const client = new Client({ name:'test-client', version:'1.0.0' });
  await client.connect(transport); t.after(() => client.close());
  const listed = await client.listTools();
  assert.deepEqual(listed.tools.map(tool => tool.name), ['design_scout_search_sources','design_scout_publish_project_files','design_scout_list_results','design_scout_read_result_page','design_scout_save_source','design_scout_set_source_enabled','design_scout_delete_source','design_scout_update_settings','design_scout_save_result']);
  for (const tool of listed.tools) {
    assert.deepEqual(tool._meta['chatos/skillGate'], { allOf:['web-design-scout'] });
    const schema = JSON.stringify(tool.inputSchema);
    assert.equal(/projectId|workspaceId|absolutePath|dataPath|runtimeSession/i.test(schema), false);
  }
  const response = await client.callTool({ name:'design_scout_search_sources', arguments:{ limit:3 } });
  assert.equal(response.isError, false);
  assert.equal(response.structuredContent.sources.length, 3);
  assert.equal(response.structuredContent.resultAccess.userProvidedUrlRequired, false);
  assert.equal(response.structuredContent.resultAccess.userSurface.tab, 'results');
  assert.deepEqual(response.structuredContent.runtimeContext, { kind:'project', projectId:'project-1', projectName:'Site', workspaceId:'workspace-1', workspaceBound:true, projectToolsRoot:'.' });
  const invalid = await client.callTool({ name:'design_scout_save_source', arguments:{ mode:'invalid' } });
  assert.equal(invalid.isError, true);
  assert.equal(invalid.structuredContent.error.code, 'INVALID_ARGUMENT');
  const saved = await client.callTool({ name:'design_scout_publish_project_files', arguments:{ title:'MCP Website', outputKind:'svg', expectedPageCount:2, sourceIds:['builtin:land-book'], pages:[{key:'home',title:'Home',path:'design/home.svg',format:'svg',viewport:'desktop'},{key:'chat',title:'Chat',path:'design/chat.svg',format:'svg',viewport:'desktop'}] } });
  assert.equal(saved.isError, false);
  assert.equal(saved.structuredContent.result.pages.length,2);
  assert.equal(saved.structuredContent.result.pages[1].format,'svg');
  assert.equal(saved.structuredContent.receipt.acceptedPageCount,2);
  assert.equal(saved.structuredContent.result.pageCount,2);
  assert.match(saved.structuredContent.result.pages[0].sha256,/^[a-f0-9]{64}$/);
  assert.equal(saved.structuredContent.result.sourceIds[0], 'builtin:land-book');
  assert.equal(saved.structuredContent.resultAccess.modelTools.readPage, 'design_scout_read_result_page');
  assert.equal(Object.hasOwn(saved.structuredContent.result.pages[0], 'content'), false);
  assert.equal(saved.structuredContent.runtimeContext.projectId, 'project-1');
  const listedResults = await client.callTool({ name:'design_scout_list_results', arguments:{ query:'MCP', limit:5 } });
  assert.equal(listedResults.structuredContent.totalMatched,1);
  assert.equal(listedResults.structuredContent.resultAccess.userProvidedUrlRequired,false);
  assert.equal(listedResults.structuredContent.results[0].id,saved.structuredContent.result.id);
  const page=saved.structuredContent.result.pages[1];
  const read = await client.callTool({ name:'design_scout_read_result_page', arguments:{ resultId:saved.structuredContent.result.id,pageId:page.id } });
  assert.match(read.structuredContent.content,/<svg/);
  assert.equal(read.structuredContent.resultAccess.userSurface.componentKey,'design-scout-settings');
  assert.equal(read.content[0].text.includes('<svg'),false);
  const spoofed = await client.callTool({ name:'design_scout_read_result_page', arguments:{ resultId:saved.structuredContent.result.id,pageId:page.id,projectId:'other' } });
  assert.equal(spoofed.isError,true);
  assert.equal(spoofed.structuredContent.error.code,'INVALID_ARGUMENT');
  const wrongCount = await client.callTool({ name:'design_scout_publish_project_files', arguments:{ title:'Bad',outputKind:'svg',expectedPageCount:2,pages:[{key:'home',title:'Home',path:'design/home.svg',format:'svg'}] } });
  assert.equal(wrongCount.isError,true);
  assert.equal(wrongCount.structuredContent.error.code,'PAGE_COUNT_MISMATCH');
});
