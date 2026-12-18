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
const review = { pass: true, intent: 'Find editions', observation: 'The large title anchors the opening view.',
  decision: 'Keep the compact header and the inline action.' };
const visual = seed => ({ pixels: Buffer.from(Array.from({length: 2304}, (_,i) => (seed + i) % 256)).toString('base64'),
  issues: [], animations: 0, reducedMotion: false });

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
  assert.equal((await library.check(binding, viewports)).technicalReady, true);
  assert.equal((await library.deliver(binding, viewports)).delivered, false);
  binding = (await library.review(binding, review, viewports)).binding;
  const delivered = (await library.deliver(binding, viewports)).binding;
  const draft = (await library.startEdit(delivered)).binding;
  const changed = (await library.saveSvg(draft, { mode: 'replace', svg: svg('New mobile') })).binding;
  assert.match((await library.readSvg(delivered)).svg, />Mobile</);
  assert.match((await library.readSvg(changed)).svg, /New mobile/);
  assert.deepEqual((await library.check(changed, viewports)).missing, [{ panel: 'Home', variant: 'Mobile' }]);
  await assert.rejects(library.recordRender(draft, mobile, 'desktop'), hasCode('WRITE_CONFLICT'));
  const removed = await library.delete(changed, 'board');
  assert.equal(removed.remaining, 1);
  assert.equal((await library.check(removed.binding, viewports)).technicalReady, true);
  assert.equal((await library.check(removed.binding, viewports)).ready, false);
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
  binding = (await library.review(binding, review, viewports)).binding;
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

test('explores real files before expansion and restores a selected composition with its assets', async t => {
  const {library} = await fixture(t);
  let {binding} = await library.create({title:'Scenes', kind:'static-site', directionMode:'explore', motionRequired:true});
  const first = {name:'Valley',focus:'Wide view and path'};
  const second = {name:'Shore',focus:'Foreground ripples'};
  const choose = {name:first.name,reason:'The path leads to the primary action.'};
  const save = async (copy,css) => {
    binding = (await library.saveSiteFiles(binding, {changes:[write('index.html',html(copy)), write('style.css',css)]})).binding;
  };
  await save('Dawn','body{color:gold}');
  await assert.rejects(library.saveDirection(binding,first),hasCode('INVALID_CONTENT'));
  await assert.rejects(library.saveSiteFiles(binding,{changes:[write('next.html',html('Next'))]}),hasCode('INVALID_ARGUMENT'));
  await library.recordRender(binding,'index.html','desktop',visual(1));
  const thumbnail = Buffer.from([255,216,255,217]);
  binding = (await library.saveDirection(binding,first,thumbnail.toString('base64'))).binding;
  await assert.rejects(library.chooseDirection(binding,choose),hasCode('INVALID_ARGUMENT'));
  await assert.rejects(library.saveDirection(binding,second),hasCode('INVALID_CONTENT'));
  await save('Dusk','body{color:blue}');
  await library.recordRender(binding,'index.html','mobile',visual(80));
  await assert.rejects(library.saveDirection(binding,second),/same viewport/);
  await library.recordRender(binding,'index.html','desktop',visual(80));
  binding = (await library.saveDirection(binding,second)).binding;
  assert.equal((await library.deliver(binding,['desktop'])).delivered,false);
  const chosen = await library.chooseDirection(binding,choose);
  binding = chosen.binding;
  assert.equal(chosen.design.direction.chosen,first.name);
  assert.deepEqual(await library.directionImage(binding,0),thumbnail);
  assert.match((await library.readSiteFile(binding,'index.html')).text,/Dawn/);
  assert.match((await library.readSiteFile(binding,'style.css')).text,/gold/);
  binding = (await library.saveSiteFiles(binding,{changes:[write('next.html',html('Next'))]})).binding;
  for (const route of ['index.html','next.html']) await library.recordRender(binding,route,'desktop',visual(1));
  assert.match((await library.check(binding,['desktop'])).findings[0].reason, /Motion requested/);
  assert.equal((await library.recordMotion(binding,'index.html','desktop',visual(1))).changedCells,0);
  assert.match((await library.check(binding,['desktop'])).findings[0].reason, /No visible change/);
  assert.equal((await library.review(binding,review,['desktop'])).recorded,false);
  assert.equal((await library.recordMotion(binding,'index.html','desktop',visual(60))).changedCells,768);
  assert.equal((await library.recordMotion(binding,'index.html','desktop',visual(1))).changedCells,0);
  const checks = await library.check(binding,['desktop']);
  assert.equal(checks.motion[0].changedCells,768);
  assert.equal(checks.similar[0].matchingPercent,100);
  assert.equal(checks.ready,false);
  const incomplete = await library.review(binding,review,['desktop']);
  assert.match(incomplete.next,/motion/);
  const motion = {...review,motion:'An opening sequence resolves into a still frame.'};
  const pending = await library.review(incomplete.binding,motion,['desktop']);
  assert.match(pending.next,/similarity/);
  assert.equal((await library.deliver(pending.binding,['desktop'])).delivered,false);
  const passed = await library.review(pending.binding,{...motion,similarityReason:'Same view before and after navigation.'},['desktop']);
  assert.equal((await library.deliver(passed.binding,['desktop'])).delivered,true);
});

test('compares SVG compositions across palette swaps and permits a different layout', async t => {
  const {library} = await fixture(t);
  let {binding} = await library.create({title:'Poster',kind:'svg',directionMode:'explore'});
  async function render(mode, color, side) {
    const artwork = '<svg viewBox="0 0 32 24"><rect width="16" height="24" x="' + side +
      '" fill="rgb(' + color + ',0,0)"/></svg>';
    binding = (await library.saveSvg(binding,{title:'Poster',mode,svg:artwork})).binding;
    const pixels = Buffer.alloc(2304,255);
    for (let y=0; y<24; y++) for (let x=side; x<side+16; x++) pixels.set([color,0,0],(y*32+x)*3);
    await library.recordRender(binding,binding.target,'desktop',{...visual(1),pixels:pixels.toString('base64')});
  }
  await render('add',120,0);
  binding = (await library.saveDirection(binding,{name:'A',focus:'Left edge'})).binding;
  await render('replace',200,0);
  await assert.rejects(library.saveDirection(binding,{name:'B',focus:'New color'}),/composition/);
  await render('replace',200,8);
  binding = (await library.saveDirection(binding,{name:'B',focus:'Centered block'})).binding;
  binding = (await library.chooseDirection(binding,{name:'A',reason:'Leaves space for copy.'})).binding;
  assert.match((await library.readSvg(binding)).svg,/rgb\(120,0,0\)/);
});

test('respects reduced motion but still requires a visual decision', async t => {
  const {library} = await fixture(t);
  let {binding} = await library.create({title:'Quiet',kind:'static-site',motionRequired:true});
  binding = (await library.saveSiteFiles(binding,{changes:[write('index.html',html('Still'))]})).binding;
  await library.recordRender(binding,'index.html','desktop',{...visual(1),reducedMotion:true});
  const pending = await library.review(binding,review,['desktop']);
  assert.match(pending.next,/motion/);
  const complete = await library.review(pending.binding,{...review,motion:'Reduced motion is enabled. Static content is visible.'},['desktop']);
  assert.equal(complete.ready,true);
});

test('blocks empty pages, flat renders and clipped focus even when render records exist', async t => {
  const {library} = await fixture(t);
  let {binding} = await library.create({title:'Blank',kind:'static-site'});
  const save = async copy => {
    binding = (await library.saveSiteFiles(binding,{changes:[write('index.html',html(copy))]})).binding;
  };
  await save(' <!-- empty -->');
  for (const v of viewports) await library.recordRender(binding,'index.html',v);
  assert.match((await library.check(binding,viewports)).findings[0].reason,/Empty/);
  assert.equal((await library.review(binding,review,viewports)).recorded,false);
  assert.equal((await library.deliver(binding,viewports)).delivered,false);
  await save('<script src="data:,"></script>');
  await library.recordRender(binding,'index.html','desktop',{...visual(0),pixels:Buffer.alloc(2304,255).toString('base64')});
  await library.recordRender(binding,'index.html','mobile',{...visual(1),issues:['Clipped focal element: bottle']});
  const rejected = await library.check(binding,viewports);
  assert.equal(rejected.missing.length,0);
  assert.equal(rejected.findings.length,2);
  assert.equal(rejected.technicalReady,false);
  await assert.rejects(library.recordRender(binding,'index.html','mobile',{}),hasCode('INVALID_ARGUMENT'));
  await save('Fixed');
  for (const v of viewports) await library.recordRender(binding,'index.html',v,visual(21));
  binding = (await library.review(binding,{...review,pass:false},viewports)).binding;
  await library.recordRender(binding,'index.html','desktop',visual(22));
  await assert.rejects(library.review(binding,review,viewports),hasCode('INVALID_CONTENT'));
  await save('Updated');
  for (const v of viewports) await library.recordRender(binding,'index.html',v,visual(30));
  binding = (await library.review(binding,review,viewports)).binding;
  await save('New edit');
  assert.equal((await library.check(binding,viewports)).review,undefined);
});
