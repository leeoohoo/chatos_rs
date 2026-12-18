import test from 'node:test';
import assert from 'node:assert/strict';
import { createHmac } from 'node:crypto';
import { spawn } from 'node:child_process';
import { mkdtemp, rm } from 'node:fs/promises';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const freePort = () => new Promise(resolve => { const server=net.createServer(); server.listen(0,'127.0.0.1',()=>{const port=server.address().port;server.close(()=>resolve(port))}) });
const waitFor = (child, text) => new Promise((resolve,reject)=>{const timer=setTimeout(()=>reject(new Error('server start timeout')),5000);child.stdout.on('data',chunk=>{if(String(chunk).includes(text)){clearTimeout(timer);resolve()}});child.once('exit',code=>reject(new Error(`server exited ${code}`))) });

test('settings server authenticates and serves context, sources, settings, isolated design previews and UI', async t => {
  const dataRoot=await mkdtemp(path.join(os.tmpdir(),'design-scout-http-'));const port=await freePort();const token='test-secret-token';
  const child=spawn(process.execPath,[path.join(root,'dist/settings-server.mjs')],{env:{...process.env,CHATOS_PLUGIN_ROOT:root,WEB_DESIGN_SCOUT_DATA_DIR:dataRoot,CHATOS_PLUGIN_APP_HOST:'127.0.0.1',CHATOS_PLUGIN_APP_PORT:String(port),CHATOS_PLUGIN_APP_TOKEN:token,CHATOS_CONTEXT_SCOPE:'project',CHATOS_PROJECT_ID:'p1'}});
  t.after(()=>{child.kill();return rm(dataRoot,{recursive:true,force:true})});await waitFor(child,'is available');const base=`http://127.0.0.1:${port}`;
  assert.equal((await fetch(`${base}/api/context`)).status,401);
  const challenge='abcdefghijklmnopqrstuvwxyzABCDEF';const health=await fetch(`${base}/api/health`,{headers:{'x-chatos-plugin-challenge':challenge}});
  assert.equal(health.status,200);assert.equal(health.headers.get('x-chatos-plugin-proof'),createHmac('sha256',token).update(challenge).digest('base64url'));
  const headers={'x-chatos-plugin-token':token};const context=await (await fetch(`${base}/api/context`,{headers})).json();assert.equal(context.projectId,'p1');assert.equal(JSON.stringify(context).includes(dataRoot),false);
  const sources=await (await fetch(`${base}/api/sources`,{headers})).json();assert.equal(sources.sources.length,60);
  const settings=await (await fetch(`${base}/api/settings`,{headers})).json();assert.equal(settings.settings.maxReferencesPerTask,5);
  const get = async pathname => {
    const response = await fetch(base + pathname, { headers });
    assert.equal(response.status, 200);
    return response.json();
  };
  const post = async (operation, body, auth = headers) => fetch(base + '/api/design/' + operation, {
    method: 'POST', headers: { ...auth, 'content-type': 'application/json' }, body: JSON.stringify(body)
  });
  assert.deepEqual(await get('/api/designs'), { designs: [] });

  const newSite = await post('create', { title: 'HTTP site', kind: 'static-site' });
  assert.equal(newSite.status, 201);
  const draft = (await newSite.json()).binding;
  const saved = await post('files', { selection: draft, batch: { changes: [
    { op: 'write', path: 'index.html', text: '<!doctype html><html><head><link rel="stylesheet" href="/site.css"></head><body><a href="/work/">Work</a></body></html>' },
    { op: 'write', path: 'work/index.html', text: '<!doctype html><html><body><script src="../site.js"></script>Work and local assets</body></html>' },
    { op: 'write', path: 'site.css', text: 'body{background:#f0a;background-image:url(/poster.svg)}' },
    { op: 'write', path: 'site.js', text: 'document.body.dataset.ready="1";' },
    { op: 'write', path: 'poster.svg', text: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 30 40"><path d="M0 0h30v40H0z"/></svg>' }
  ] } });
  assert.equal(saved.status, 200);
  const selection = (await saved.json()).binding;

  const grant = await (await post('preview', { selection })).json();
  assert.notEqual(grant.origin, base);
  assert.equal((await post('validate-preview', { url: 'http://127.0.0.1:1/.preview/invalid' })).status, 403);
  assert.equal((await post('validate-preview', { url: grant.url })).status, 200);
  const untrusted = { cookie: 'CHATOS_PLUGIN_APP_SESSION=' + token };
  assert.equal((await post('validate-preview', { url: grant.url }, untrusted)).status, 403);
  assert.equal((await post('record-render', { selection, target: 'index.html', viewport: 'desktop' }, untrusted)).status, 403);

  const redirect = await fetch(grant.url, { redirect: 'manual' });
  assert.equal(redirect.status, 302);
  const previewHeaders = { cookie: redirect.headers.get('set-cookie').split(';')[0] };
  assert.equal((await fetch(grant.origin + '/site.css')).status, 403);
  const preview = await fetch(grant.origin + redirect.headers.get('location'), { headers: previewHeaders });
  assert.match(preview.headers.get('content-security-policy'), /form-action 'none'/);
  assert.match(await preview.text(), /scout.preview.route/);
  assert.match(await (await fetch(grant.origin + '/work/', { headers: previewHeaders })).text(), /Work and local assets/);
  assert.match((await fetch(grant.origin + '/site.css', { headers: previewHeaders })).headers.get('content-type'), /^text\/css/);
  assert.match((await fetch(grant.origin + '/site.js', { headers: previewHeaders })).headers.get('content-type'), /^text\/javascript/);
  assert.match((await fetch(grant.origin + '/poster.svg', { headers: previewHeaders })).headers.get('content-type'), /^image\/svg\+xml/);
  assert.equal((await fetch(grant.origin + '/api/settings', { headers: previewHeaders })).status, 404);
  assert.equal((await fetch(grant.origin + '/index.html', { method: 'POST', headers: previewHeaders })).status, 405);

  const edited = await post('files', { selection, batch: { changes: [{ op: 'write', path: 'site.css', text: 'body{color:teal}' }] } });
  assert.equal(edited.status, 200);
  assert.equal((await fetch(grant.origin + '/site.css', { headers: previewHeaders })).status, 410);
  assert.equal((await post('record-render', { selection, target: 'index.html', viewport: 'desktop' })).status, 409);
  assert.equal((await post('revoke-preview', { url: grant.url })).status, 200);
  assert.equal((await post('validate-preview', { url: grant.url })).status, 403);

  const boards = (await (await post('create', { title: 'Boards', kind: 'svg' })).json()).binding;
  const board = (await (await post('board', { selection: boards, board: { title: 'Home', mode: 'add',
    svg: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10"><rect width="10" height="10"/></svg>' } })).json()).binding;
  const boardURL = ['/api/designs', board.id, board.version, board.revision, 'boards', board.target].join('/');
  const svg = await fetch(base + boardURL, { headers });
  assert.match(svg.headers.get('content-type'), /^image\/svg\+xml/);
  assert.match(svg.headers.get('content-security-policy'), /sandbox/);
  assert.equal((await post('remove', { selection: board, scope: 'board' })).status, 200);
  assert.equal((await get('/api/designs')).designs.length, 2);
  const unsupported=await fetch(`${base}/api/sources`,{method:'POST',headers:{...headers,'content-type':'text/plain'},body:'{}'});assert.equal(unsupported.status,415);
  const createdResponse=await fetch(`${base}/api/sources`,{method:'POST',headers:{...headers,'content-type':'application/json'},body:JSON.stringify({url:'https://example.com/http',title:'HTTP Source',kind:'showcase',tags:['landing'],industries:[],visibility:'full',usage:'inspiration-only'})});
  assert.equal(createdResponse.status,201);const created=await createdResponse.json();
  const patchedResponse=await fetch(`${base}/api/sources/${encodeURIComponent(created.source.id)}`,{method:'PATCH',headers:{...headers,'content-type':'application/json'},body:JSON.stringify({expectedUpdatedAt:created.source.updatedAt,patch:{description:'Updated once',enabled:false}})});
  assert.equal(patchedResponse.status,200);const patched=await patchedResponse.json();assert.equal(patched.storeRevision,2);assert.equal(patched.source.enabled,false);
  const disabled=await (await fetch(`${base}/api/sources?enabled=false`,{headers})).json();assert.equal(disabled.sources.length,1);assert.equal(disabled.stats.total,1);assert.equal(disabled.stats.enabled,0);
  const html=await fetch(base,{headers});assert.equal(html.status,200);const ui=await html.text();assert.match(ui,/Web Design Scout/);assert.match(ui,/role="tablist"/);assert.match(ui,/data-tab-page="results"/);assert.match(ui,/data-tab-page="library"/);
});
