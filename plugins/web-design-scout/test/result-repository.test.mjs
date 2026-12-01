import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdir, mkdtemp, rm, symlink, writeFile } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { ResultRepository } from '../dist/result-repository.mjs';

async function fixture(t, dataRoot, context) {
  const repository = new ResultRepository(dataRoot, context);
  await repository.initialize();
  return repository;
}

test('stores and reads multi-page SVG and HTML result sets only inside the Host-injected project scope', async t => {
  const dataRoot = await mkdtemp(path.join(os.tmpdir(), 'design-scout-results-'));
  t.after(() => rm(dataRoot, { recursive:true, force:true }));
  const projectA = await fixture(t, dataRoot, { kind:'project', projectId:'project-a', workspaceId:'workspace-1', workspaceBound:true, projectToolsRoot:'.' });
  const projectB = await fixture(t, dataRoot, { kind:'project', projectId:'project-b', workspaceId:'workspace-1', workspaceBound:true, projectToolsRoot:'.' });
  const saved = await projectA.save({ title:'Concept', summary:'Verified concept', sourceIds:['builtin:land-book'], pages:[{title:'Home',path:'index.html',format:'html',content:'<!doctype html><html><body>Home</body></html>'},{title:'Flow',path:'flow.svg',format:'svg',content:'<svg viewBox="0 0 20 10"><rect width="20" height="10"/></svg>'}] });
  assert.equal((await projectA.list()).length,1);
  assert.equal((await projectB.list()).length,0);
  assert.equal(saved.result.pages.length,2);
  const svgPage=saved.result.pages[1];
  const read = await projectA.readContent(saved.result.id,svgPage.id);
  assert.match(read.content.toString('utf8'),/<svg/);
  const listed = await projectA.listForModel({ query:'concept', limit:5 });
  assert.equal(listed.totalMatched,1);
  assert.equal(listed.results[0].id,saved.result.id);
  const modelRead = await projectA.readForModel({ resultId:saved.result.id,pageId:svgPage.id });
  assert.match(modelRead.content,/<rect/);
  assert.equal(modelRead.page.path,'flow.svg');
  await assert.rejects(() => projectB.readContent(saved.result.id,svgPage.id), /was not found/);
  await assert.rejects(() => projectB.readForModel({ resultId:saved.result.id,pageId:svgPage.id }), /was not found/);
});

test('rejects unknown context fields, invalid formats, and malformed result roots', async t => {
  const dataRoot = await mkdtemp(path.join(os.tmpdir(), 'design-scout-results-invalid-'));
  t.after(() => rm(dataRoot, { recursive:true, force:true }));
  const repository = await fixture(t, dataRoot, { kind:'device', workspaceBound:false });
  await assert.rejects(() => repository.save({ title:'Bad',pages:[{title:'Page',format:'svg',content:'<svg/>'}],projectId:'fake' }), /unknown field projectId/);
  await assert.rejects(() => repository.save({ title:'Bad',pages:[{title:'Page',format:'png',content:'bytes'}] }), /format must be svg or html/);
  await assert.rejects(() => repository.save({ title:'Bad',pages:[{title:'Page',format:'html',content:'<body>missing root</body>'}] }), /html root element/);
  await assert.rejects(() => repository.save({ title:'Bad',pages:[{title:'One',path:'same.html',format:'html',content:'<html></html>'},{title:'Two',path:'same.html',format:'html',content:'<html></html>'}] }), /duplicated/);
  await assert.rejects(() => repository.save({ title:'Bad',pages:[{title:'Page',path:'..\/secret.html',format:'html',content:'<html></html>'}] }), /safe project-relative/);
  await assert.rejects(() => repository.listForModel({ projectId:'fake' }), /unknown field projectId/);
  await assert.rejects(() => repository.readForModel({ resultId:'missing',pageId:'missing',workspaceId:'fake' }), /unknown field workspaceId/);
});

test('publishes 26 independent SVG files from the Host workspace and rejects verification or escaped files', async t => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'design-scout-project-files-'));
  t.after(() => rm(root, { recursive:true, force:true }));
  const dataRoot = path.join(root, 'data');
  const workspaceRoot = path.join(root, 'workspace');
  const pageRoot = path.join(workspaceRoot, 'design');
  await mkdir(pageRoot, { recursive:true });
  const pages = [];
  for (let index = 1; index <= 26; index += 1) {
    const name = 'page-' + String(index).padStart(2, '0');
    await writeFile(path.join(pageRoot, name + '.svg'), '<svg viewBox="0 0 100 100"><text x="10" y="20">' + name + '</text></svg>');
    pages.push({ key:name, title:name, path:'design/' + name + '.svg', format:'svg', viewport:'desktop' });
  }
  const repository = new ResultRepository(
    dataRoot,
    { kind:'project', projectId:'project-26', workspaceId:'workspace-26', workspaceBound:true, projectToolsRoot:'.' },
    { hostScopeId:'scope-26', workspaceRoot }
  );
  await repository.initialize();
  const published = await repository.publishProjectFiles({
    title:'Twenty-six pages',
    outputKind:'svg',
    expectedPageCount:26,
    pages
  });
  assert.equal(published.result.pages.length,26);
  assert.equal(published.receipt.acceptedPageCount,26);
  assert.equal(new Set(published.result.pages.map(page => page.path)).size,26);
  assert.equal(published.result.pages.every(page => page.sha256?.length === 64),true);

  await mkdir(path.join(workspaceRoot, '_verification'), { recursive:true });
  await writeFile(path.join(workspaceRoot, '_verification/contact.svg'), '<svg viewBox="0 0 10 10"></svg>');
  await assert.rejects(() => repository.publishProjectFiles({
    title:'Contact sheet',
    outputKind:'svg',
    expectedPageCount:1,
    pages:[{key:'contact',title:'Contact',path:'_verification/contact.svg',format:'svg'}]
  }), error => error.code === 'VERIFICATION_FILE_FORBIDDEN');

  const outside = path.join(root, 'outside.svg');
  await writeFile(outside, '<svg viewBox="0 0 10 10"></svg>');
  await symlink(outside, path.join(pageRoot, 'escape.svg'));
  await assert.rejects(() => repository.publishProjectFiles({
    title:'Escape',
    outputKind:'svg',
    expectedPageCount:1,
    pages:[{key:'escape',title:'Escape',path:'design/escape.svg',format:'svg'}]
  }), error => error.code === 'PAGE_PATH_OUTSIDE_WORKSPACE');
});
