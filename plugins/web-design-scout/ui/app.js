import { setupDesigns } from '/designs.js';
const kinds = ['showcase', 'product-ui', 'component', 'typography', 'color', 'photo', 'illustration', 'icon', 'motion'];
const labels = {
  showcase: '网站画廊', 'product-ui': '产品界面', component: '组件/设计系统',
  typography: '字体', color: '配色', photo: '摄影', illustration: '插画',
  icon: '图标', motion: '动效', builtin: '内置', user: '用户', ai: 'AI'
};
const $ = (id) => document.getElementById(id);
let sources = [];
let revision = 0;
let settings;

for (const select of [$('kind'), $('source-kind')]) {
  for (const kind of kinds) select.add(new Option(labels[kind], kind));
}

const request = async (url, options = {}) => {
  const response = await fetch(url, {
    ...options,
    headers: {
      ...(options.body ? { 'Content-Type': 'application/json' } : {}),
      ...(options.headers || {})
    }
  });
  const data = await response.json();
  if (!response.ok) throw new Error(data.error?.message || '请求失败');
  return data;
};
const values = (id) => $(id).value.split(',').map((value) => value.trim()).filter(Boolean);
const escapeHtml = (value) => String(value).replace(/[&<>"']/g, (character) => ({
  '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;'
}[character]));

function notice(message, error = false) {
  const element = $('notice');
  element.hidden = !message;
  element.textContent = message || '';
  element.style.background = error ? '#48262a' : '';
}

function selectTab(name) {
  const active = name === 'library' ? 'library' : 'results';
  for (const tab of document.querySelectorAll('[data-tab]')) {
    const selected = tab.dataset.tab === active;
    tab.setAttribute('aria-selected', String(selected));
    tab.tabIndex = selected ? 0 : -1;
  }
  for (const page of document.querySelectorAll('[data-tab-page]')) {
    page.hidden = page.dataset.tabPage !== active;
  }
}

function syncTab() {
  selectTab(location.hash.slice(1));
}

function query() {
  const parameters = new URLSearchParams();
  if ($('search').value) parameters.set('q', $('search').value);
  if ($('kind').value) parameters.set('kind', $('kind').value);
  if ($('origin').value) parameters.set('origin', $('origin').value);
  parameters.set('enabled', $('enabled').value);
  return '?' + parameters;
}

async function load() {
  try {
    const [context, data, preferences] = await Promise.all([
      request('/api/context'),
      request('/api/sources' + query()),
      request('/api/settings')
    ]);
    sources = data.sources;
    revision = preferences.storeRevision;
    settings = preferences.settings;
    renderContext(context);
    renderStats(data.stats);
    renderSources();
    renderSettings();
  } catch (error) {
    notice(error.message, true);
  }
}

function renderContext(context) {
  $('context').textContent = context.kind === 'project'
    ? '当前项目 · ' + (context.projectName || context.projectId || '已绑定')
    : context.kind === 'workspace'
      ? '当前工作区已绑定'
      : '设备级来源库';
}

function renderStats(stats) {
  $('stat-total').textContent = stats.total;
  $('stat-enabled').textContent = stats.enabled;
  $('stat-custom').textContent = stats.user + stats.ai;
  $('stat-builtin').textContent = stats.builtin;
}

function renderSettings() {
  if (!settings) return;
  $('max-references').value = String(settings.maxReferencesPerTask);
  $('default-output').value = settings.defaultOutput;
  $('allow-discovery').checked = settings.allowAiDiscovery;
  $('verify-desktop').checked = settings.verifyDesktop;
  $('verify-mobile').checked = settings.verifyMobile;
  $('allow-remote').checked = settings.allowRemoteAssets;
}

function renderSources() {
  const root = $('source-list');
  root.replaceChildren();
  if (!sources.length) {
    const empty = document.createElement('div');
    empty.className = 'empty';
    empty.textContent = $('search').value.trim() && settings?.allowAiDiscovery
      ? '库中没有足够相关的来源。设计时 AI 可用浏览器继续寻找具体作品。'
      : '没有匹配的来源，可调整关键词或添加参考作品。';
    root.append(empty);
    return;
  }
  for (const source of sources) {
    const card = document.createElement('article');
    card.className = 'source-card';
    const access = source.accessNote ? '<span class="pill access">访问限制已标记</span>' : '';
    const visibility = source.availability === 'available'
      ? '完整可参考'
      : source.availability === 'limited'
        ? '可见内容可参考'
        : '当前不可用';
    card.innerHTML =
      '<div><div class="meta"><span class="pill">' + labels[source.kind] + '</span><span class="pill">' + labels[source.origin] + '</span>' +
      '<span class="pill">' + visibility + '</span>' + access + '</div>' +
      '<h3>' + escapeHtml(source.title) + '</h3><a href="' + escapeHtml(source.url) + '" target="_blank" rel="noreferrer">' +
      escapeHtml(new URL(source.url).hostname) + '</a><p>' + escapeHtml(source.description || '暂无简介') + '</p><div class="tags">' +
      source.tags.slice(0, 5).map((tag) => '<span class="pill">' + escapeHtml(tag) + '</span>').join('') + '</div></div>' +
      '<div class="card-actions"><button class="toggle ' + (source.enabled ? 'on' : '') + '" aria-label="' +
      (source.enabled ? '停用' : '启用') + '"></button><button class="edit">编辑</button></div>';
    const [toggle, edit] = card.querySelectorAll('button');
    toggle.onclick = () => setEnabled(source, !source.enabled);
    edit.onclick = () => openEdit(source);
    root.append(card);
  }
}

async function setEnabled(source, enabled) {
  try {
    await request('/api/sources/' + encodeURIComponent(source.id), {
      method: 'PATCH',
      body: JSON.stringify({ expectedUpdatedAt: source.updatedAt, patch: { enabled } })
    });
    await load();
    notice(enabled ? '来源已启用' : '来源已停用');
  } catch (error) {
    notice(error.message, true);
  }
}

function openEdit(source) {
  $('source-form').reset();
  $('source-id').value = source?.id || '';
  $('source-updated').value = source?.updatedAt || '';
  $('dialog-title').textContent = source ? '编辑来源' : '添加来源';
  $('source-url').value = source?.url || '';
  $('source-title').value = source?.title || '';
  $('source-kind').value = source?.kind || 'showcase';
  $('source-description').value = source?.description || '';
  $('source-tags').value = (source?.tags || []).join(', ');
  $('source-industries').value = (source?.industries || []).join(', ');
  $('source-languages').value = (source?.languages || []).join(', ');
  $('source-visibility').value = source?.visibility || 'unknown';
  $('source-access').value = source?.accessNote || '';
  $('source-usage').value = source?.usage || 'inspiration-only';
  $('source-license').value = source?.licenseNote || '';
  const builtin = source?.origin === 'builtin';
  $('source-url').disabled = builtin;
  $('source-title').disabled = builtin;
  $('source-kind').disabled = builtin;
  $('delete-source').hidden = !source || builtin;
  $('source-dialog').showModal();
}

$('source-form').addEventListener('submit', async (event) => {
  event.preventDefault();
  const id = $('source-id').value;
  const source = {
    url: $('source-url').value,
    title: $('source-title').value,
    description: $('source-description').value || undefined,
    kind: $('source-kind').value,
    tags: values('source-tags'),
    industries: values('source-industries'),
    languages: values('source-languages'),
    visibility: $('source-visibility').value,
    accessNote: $('source-access').value || undefined,
    usage: $('source-usage').value,
    licenseNote: $('source-license').value || undefined
  };
  try {
    if (id) {
      const existing = sources.find((item) => item.id === id);
      const patch = {
        ...source,
        description: source.description ?? null,
        accessNote: source.accessNote ?? null,
        licenseNote: source.licenseNote ?? null
      };
      if (existing?.origin === 'builtin') {
        delete patch.url;
        delete patch.title;
        delete patch.kind;
      }
      await request('/api/sources/' + encodeURIComponent(id), {
        method: 'PATCH',
        body: JSON.stringify({ expectedUpdatedAt: $('source-updated').value, patch })
      });
    } else {
      await request('/api/sources', { method: 'POST', body: JSON.stringify(source) });
    }
    $('source-dialog').close();
    await load();
    notice('来源已保存');
  } catch (error) {
    notice(error.message, true);
  }
});

$('delete-source').onclick = async () => {
  const id = $('source-id').value;
  if (!id || !confirm('永久删除这个自定义来源？')) return;
  try {
    await request('/api/sources/' + encodeURIComponent(id), {
      method: 'DELETE',
      body: JSON.stringify({ expectedUpdatedAt: $('source-updated').value })
    });
    $('source-dialog').close();
    await load();
    notice('来源已删除');
  } catch (error) {
    notice(error.message, true);
  }
};

$('save-settings').onclick = async () => {
  const patch = {
    maxReferencesPerTask: Number($('max-references').value),
    defaultOutput: $('default-output').value,
    allowAiDiscovery: $('allow-discovery').checked,
    verifyDesktop: $('verify-desktop').checked,
    verifyMobile: $('verify-mobile').checked,
    allowRemoteAssets: $('allow-remote').checked
  };
  try {
    await request('/api/settings', {
      method: 'PATCH',
      body: JSON.stringify({ expectedStoreRevision: revision, patch })
    });
    await load();
    notice('偏好已保存');
  } catch (error) {
    notice(error.message, true);
  }
};

$('add-source').onclick = () => openEdit();
const tabs = [...document.querySelectorAll('[data-tab]')];
for (const tab of tabs) {
  tab.onclick = () => { location.hash = tab.dataset.tab; };
  tab.onkeydown = (event) => {
    if (!['ArrowLeft', 'ArrowRight', 'Home', 'End'].includes(event.key)) return;
    event.preventDefault();
    const target = event.key === 'Home'
      ? tabs[0]
      : event.key === 'End'
        ? tabs.at(-1)
        : tabs[(tabs.indexOf(tab) + (event.key === 'ArrowRight' ? 1 : -1) + tabs.length) % tabs.length];
    location.hash = target.dataset.tab;
    target.focus();
  };
}
window.addEventListener('hashchange', syncTab);
syncTab();
let timer;
for (const id of ['kind', 'origin', 'enabled']) $(id).onchange = load;
$('search').oninput = () => {
  clearTimeout(timer);
  timer = setTimeout(load, 180);
};
load();
setupDesigns(request, notice);
