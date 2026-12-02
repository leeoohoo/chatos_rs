import assert from 'node:assert/strict';
import { access, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { DesignLibrary } from '../dist/design-library.mjs';

async function fixture(t) {
  const dataRoot = await mkdtemp(path.join(os.tmpdir(), 'scout-design-test-'));
  t.after(() => rm(dataRoot, { recursive: true, force: true }));
  return { dataRoot, library: new DesignLibrary(dataRoot, 'project-a') };
}

const svg = text => '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><text x="10" y="20">' + text + '</text></svg>';
const html = content => '<!doctype html><html><body>' + content + '</body></html>';
const write = (path, text) => ({ op: 'write', path, text });
const hasCode = code => error => error.code === code;
const viewports = ['desktop', 'mobile'];

test('starts empty on fresh install and upgrade and never loads legacy project pages', async t => {
  const { dataRoot, library } = await fixture(t);
  assert.deepEqual(await library.list(), []);
  await assert.rejects(access(path.join(dataRoot, 'results-v2')));
  const oldIndex = path.join(dataRoot, 'results', 'project-a.json');
  await mkdir(path.dirname(oldIndex));
  const legacy = JSON.stringify({ title: '折子戏', pages: Array.from({ length: 6 }, (_, i) => ({ path: 'design/page-' + i + '.svg' })) });
  await writeFile(oldIndex, legacy);
  assert.deepEqual(await new DesignLibrary(dataRoot, 'project-a').list(), []);
  await assert.rejects(access(path.join(dataRoot, 'results-v2')));
  const { binding } = await library.create({ title: 'Fresh design', kind: 'svg' });
  assert.equal((await library.list()).length, 1);
  const other = new DesignLibrary(dataRoot, 'project-b');
  assert.deepEqual(await other.list(), []);
  await assert.rejects(other.validateSelection(binding), hasCode('RESULT_NOT_FOUND'));
  await assert.rejects(new DesignLibrary(dataRoot).list(), hasCode('PROJECT_REQUIRED'));
  assert.equal(await readFile(oldIndex, 'utf8'), legacy);
});

test('delivers independent SVG boards and invalidates only a changed board across revisions', async t => {
  const { library } = await fixture(t);
  let { binding } = await library.create({ title: 'Program', kind: 'svg' });
  await assert.rejects(library.saveSvg(binding, { title: 'Invalid', mode: 'add', svg: '<svg><script/></svg>' }), hasCode('INVALID_SVG'));
  ({ binding } = await library.saveSvg(binding, { title: 'Home', variant: 'Desktop', mode: 'add', svg: svg('Home') }));
  const home = binding.target;
  ({ binding } = await library.saveSvg(binding, { title: 'Home', variant: 'Mobile', mode: 'add', svg: svg('Mobile') }));
  const mobile = binding.target;
  await assert.rejects(library.readSvg(binding, 'Home'), hasCode('AMBIGUOUS_BOARD'));
  await library.recordRender(binding, home, 'desktop');
  assert.deepEqual((await library.check(binding, viewports)).missing, [{ panel: 'Home', variant: 'Mobile' }]);
  assert.equal((await library.deliver(binding, viewports)).delivered, false);
  await library.recordRender(binding, mobile, 'desktop');
  const delivered = (await library.deliver(binding, viewports)).binding;
  const draft = (await library.startEdit(delivered)).binding;
  const changed = (await library.saveSvg(draft, { mode: 'replace', svg: svg('New mobile') })).binding;
  assert.match((await library.readSvg(delivered)).svg, />Mobile</);
  assert.match((await library.readSvg(changed)).svg, /New mobile/);
  assert.deepEqual((await library.check(changed, viewports)).missing, [{ panel: 'Home', variant: 'Mobile' }]);
  await assert.rejects(library.recordRender(draft, mobile, 'desktop'), hasCode('WRITE_CONFLICT'));
  const removed = await library.delete(changed, 'board');
  assert.equal(removed.remaining, 1);
  assert.equal((await library.check(removed.binding, viewports)).ready, true);
  const discard = await library.delete(removed.binding, 'draft');
  assert.deepEqual(discard.binding, { ...delivered, target: undefined });
  assert.equal((await library.list())[0].delivered.boards.length, 2);
  await library.delete(delivered, 'design');
  assert.deepEqual(await library.list(), []);
});

test('updates a multi-file draft transactionally and checks links and exact version renders', async t => {
  const { dataRoot, library } = await fixture(t);
  let { binding } = await library.create({ title: 'Site', kind: 'static-site' });
  const first = await library.saveSiteFiles(binding, { changes: [
    write('index.html', html('<link rel="stylesheet" href="/styles/site.css"><a href="/work/">Work</a>'))
  ] });
  assert.equal(first.findings.length, 2);
  binding = first.binding;
  const otherProcess = new DesignLibrary(dataRoot, 'project-a');
  const race = await Promise.allSettled([
    library.saveSiteFiles(binding, { changes: [write('styles/site.css', 'body{color:#173}')]}),
    otherProcess.saveSiteFiles(binding, { changes: [write('styles/site.css', 'body{color:#731}')]})
  ]);
  assert.equal(race.filter(item => item.status === 'fulfilled').length, 1);
  assert.equal(race.find(item => item.status === 'rejected').reason.code, 'WRITE_CONFLICT');
  binding = race.find(item => item.status === 'fulfilled').value.binding;
  const image = Buffer.from('R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7', 'base64');
  const saved = await library.saveSiteFiles(binding, { changes: [
    write('work/index.html', html('<script src="/scripts/site.js"></script><img src="../assets/sample.gif"><a href="/">Back</a>')),
    write('scripts/site.js', 'document.documentElement.dataset.ready = "yes";'),
    { op: 'write', path: 'assets/sample.gif', attachment: 'sample.gif' }
  ] }, { assets: new Map([['sample.gif', image.toString('base64')]]) });
  binding = saved.binding;
  assert.deepEqual(saved.findings, []);
  assert.equal((await library.listSiteFiles(binding, undefined, 0, 2)).nextOffset, 2);
  assert.equal((await library.listSiteFiles(binding, 'styles/')).files.length, 1);
  assert.equal((await library.preview(binding, undefined, undefined, '/work/')).target, 'work/index.html');
  assert.deepEqual((await library.openFile(binding, 'assets/sample.gif')).bytes, image);
  assert.equal((await library.readSiteFile(binding, 'scripts/site.js')).text.includes('dataset.ready'), true);
  await assert.rejects(library.readSiteFile(binding, '../old.html'), hasCode('INVALID_PATH'));
  await assert.rejects(library.saveSiteFiles(binding, { changes: [
    write('should-not-exist.html', html('Partial')), { op: 'move', path: 'missing.html', to: 'new.html' }
  ] }), hasCode('FILE_NOT_FOUND'));
  assert.equal((await library.listSiteFiles(binding)).files.length, 5);
  for (const target of ['index.html', 'work/index.html']) {
    for (const viewport of viewports) await library.recordRender(binding, target, viewport);
  }
  const delivered = (await library.deliver(binding, viewports)).binding;
  const edit = (await library.startEdit(delivered)).binding;
  const next = await library.saveSiteFiles(edit, { changes: [
    { op: 'move', path: 'styles/site.css', to: 'styles/theme.css' },
    write('index.html', html('<link rel="stylesheet" href="/styles/theme.css"><a href="/work/">Work</a>'))
  ] });
  assert.deepEqual(next.findings, []);
  assert.equal((await library.check(next.binding, viewports)).missing.length, 4);
  assert.match((await otherProcess.readSiteFile(delivered, 'index.html')).text, /styles\/site.css/);
  assert.match((await otherProcess.readSiteFile(next.binding, 'index.html')).text, /styles\/theme.css/);
});
