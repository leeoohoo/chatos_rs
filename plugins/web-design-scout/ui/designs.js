const $ = id => document.getElementById(id);
const versionFor = item => item.delivered ? 'delivered' : 'draft';
const selectionFor = (item, version, target) => ({ id: item.id, revision: item[version].id, version, target });
const htmlPath = path => /\.html$/i.test(path);
const node = (tag, text, className) => {
  const element = document.createElement(tag);
  if (text) element.textContent = text;
  if (className) element.className = className;
  return element;
};
const button = (text, onClick, style = 'edit') => {
  const control = node('button', text, style);
  control.type = 'button';
  control.onclick = onClick;
  return control;
};

export function setupDesigns(request, notice) {
  const previewDialog = $('design-preview');
  const importDialog = $('design-import');
  const importForm = $('design-import-form');
  const versions = new Map();
  let sequence = 0;
  let previewSequence = 0;
  let currentPreview;
  let importTarget;
  let importedBoards = new WeakSet();
  let searchTimer;
  let closeRequested;
  let lastProjection = '';

  function updateHostSupport() {
    $('design-host-status').hidden = !window.chatosHost
      || window.chatosHost.capabilities().includes('host.design.allowPreview');
  }
  window.addEventListener('chatos:host-ready', updateHostSupport);
  updateHostSupport();

  const post = (operation, body) => request('/api/design/' + operation, {
    method: 'POST', body: JSON.stringify(body)
  });
  const report = work => async () => {
    try { await work(); }
    catch (error) { notice(error.message, true); }
  };

  const hostCall = (method, body) => {
    if (!window.chatosHost?.capabilities().includes(method)) {
      throw new Error('当前 ChatOS 客户端版本不支持这项操作。');
    }
    return window.chatosHost.request(method, body);
  };

  function chatAction(label, selection, mode) {
    return button(label, report(() => hostCall('host.design.chat', { selection, mode })));
  }

  function applyVersions(item, version) {
    versions.set(item.id, version);
    return refresh(true);
  }

  function svgUrl(selection) {
    return '/api/designs/' + [selection.id, selection.version, selection.revision, 'boards', selection.target]
      .map(encodeURIComponent).join('/');
  }

  function confirmRemoval(label) {
    const dialog = $('design-remove');
    $('design-remove-message').textContent = '永久删除「' + label + '」？';
    dialog.showModal();
    return new Promise(resolve => dialog.addEventListener('close', () => resolve(dialog.returnValue === 'remove'), { once: true }));
  }

  async function remove(selection, scope, label) {
    if (!(await confirmRemoval(label))) return;
    await post('remove', { selection, scope });
    await refresh();
    notice('已删除');
  }

  async function closeGrant(grant) {
    if (!grant) return;
    await post('close-preview', { selection: grant.selection, origin: grant.origin }).catch(() => {});
    if (window.chatosHost?.capabilities().includes('host.design.closePreview')) {
      await hostCall('host.design.closePreview', { origin: grant.origin }).catch(() => {});
    }
  }

  function openBoard(item, version, board) {
    const selected = selectionFor(item, version, board.id);
    const title = board.title + (board.variant ? ' · ' + board.variant : '');
    $('design-preview-title').textContent = title;
    const image = node('img');
    image.alt = title;
    image.src = svgUrl(selected);
    image.onerror = () => $('design-preview-content').replaceChildren(node('p', '画板已修改或删除，请刷新后重试。'));
    const controls = $('design-preview-controls');
    controls.replaceChildren(button('适应窗口', () => image.classList.remove('actual-size')),
      button('原始尺寸', () => image.classList.add('actual-size')),
      chatAction('让 AI 修改', selected, 'edit'));
    if (version === 'delivered') controls.append(chatAction('按这个页面实现', selected, 'implement'));
    $('design-preview-content').replaceChildren(image);
    previewDialog.showModal();
  }

  async function openSite(item, version, route) {
    const initial = selectionFor(item, version, route);
    const rev = item[version];
    const routes = rev.files.filter(file => htmlPath(file.path)).map(file => file.path);
    $('design-preview-title').textContent = item.title;
    const routeSelect = node('select');
    routeSelect.setAttribute('aria-label', '站点页面');
    for (const destination of routes) routeSelect.add(new Option(destination, destination));
    routeSelect.value = route;
    const frame = node('iframe', '', 'site-frame');
    frame.title = item.title + ' 站点预览';
    frame.setAttribute('sandbox', 'allow-scripts allow-same-origin');
    frame.referrerPolicy = 'no-referrer';
    const controls = $('design-preview-controls');
    const content = $('design-preview-content');
    const status = node('p');
    status.setAttribute('role', 'status');
    const edit = chatAction('让 AI 修改', initial, 'edit');
    const implement = chatAction('按这个页面实现', initial, 'implement');
    function bindRoute(path) {
      const selection = selectionFor(item, version, path);
      routeSelect.value = path;
      edit.onclick = report(() => hostCall('host.design.chat', { selection, mode: 'edit' }));
      implement.onclick = report(() => hostCall('host.design.chat', { selection, mode: 'implement' }));
      edit.disabled = false;
      implement.disabled = false;
    }
    function routeChanged(event) {
      if (event.source === frame.contentWindow && event.origin === currentPreview?.origin
        && event.data?.type === 'scout.preview.route' && routes.includes(event.data.route)) {
        bindRoute(event.data.route);
        status.textContent = '';
      }
    }
    window.addEventListener('message', routeChanged);
    previewDialog.addEventListener('close', () => window.removeEventListener('message', routeChanged), { once: true });
    controls.replaceChildren(routeSelect, button('返回首页', () => { routeSelect.value = rev.entry; void renderRoute(); }),
      button('桌面', () => frame.classList.remove('mobile')),
      button('手机', () => frame.classList.add('mobile')), edit);
    if (version === 'delivered') controls.append(implement);
    content.replaceChildren(status, frame);
    previewDialog.showModal();

    async function renderRoute() {
      const attempt = ++previewSequence;
      const selection = selectionFor(item, version, routeSelect.value);
      const previous = currentPreview;
      currentPreview = undefined;
      edit.disabled = true;
      implement.disabled = true;
      status.textContent = '正在启动预览…';
      await closeGrant(previous);
      try {
        const grant = await post('preview', { selection, route: routeSelect.value });
        if (attempt !== previewSequence || !previewDialog.open) {
          await closeGrant({ ...grant, selection });
          return;
        }
        currentPreview = { ...grant, selection };
        if (window.chatosHost) await hostCall('host.design.allowPreview', { url: grant.url });
        if (attempt !== previewSequence || !previewDialog.open) {
          await closeGrant({ ...grant, selection });
          return;
        }
        frame.src = grant.url;
        status.textContent = '正在打开页面…';
      } catch (error) {
        if (attempt === previewSequence) {
          status.textContent = error.message;
          const failed = currentPreview;
          currentPreview = undefined;
          await closeGrant(failed);
        }
      }
    }
    routeSelect.onchange = () => void renderRoute();
    await renderRoute();
  }

  function beginImport(item, version) {
    importTarget = item ? selectionFor(item, version) : undefined;
    importedBoards = new WeakSet();
    importForm.reset();
    $('design-title').disabled = !!item;
    $('design-kind').disabled = !!item;
    $('design-title').value = item?.title ?? '';
    $('design-kind').value = item?.kind ?? 'svg';
    $('site-entry').value = item?.[version]?.entry ?? 'index.html';
    $('design-import-title').textContent = item ? '添加到草稿' : '新增设计';
    $('design-import-error').hidden = true;
    updateImportKind();
    importDialog.showModal();
  }

  function updateImportKind() {
    const site = $('design-kind').value === 'static-site';
    $('board-import-label').hidden = site;
    $('site-import-label').hidden = !site;
    $('site-entry-label').hidden = !site;
  }

  function chooseButton(selection, option) {
    return button('选用此方案', report(async () => {
      const dialog = $('direction-confirm');
      $('direction-confirm-message').textContent = '将「' + option.name + '」的文件恢复到当前草稿？';
      dialog.returnValue = '';
      dialog.showModal();
      await new Promise(resolve => dialog.addEventListener('close', resolve, { once: true }));
      if (dialog.returnValue !== 'choose') return;
      await post('choose-direction', { selection, name: option.name });
      if (previewDialog.open) previewDialog.close();
      await refresh(true);
      notice('已选用「' + option.name + '」。点击「让 AI 修改」可继续完善这份草稿。');
    }), 'edit choose-direction');
  }

  function comparison(rev, selection) {
    const region = node('section', '', 'design-comparison');
    const choices = rev.candidates ?? rev.direction?.options;
    if (choices) {
      region.append(node('h4', rev.direction ? '视觉方向对比' : '正在探索视觉方向 · 已保存 ' + choices.length + ' 个方案'));
      const strip = node('div', '', 'directions');
      const canChoose = selection.version === 'draft' && rev.candidates?.length >= 2 && rev.currentSaved;
      choices.forEach((option, index) => {
        const selected = option.name === rev.direction?.chosen;
        const card = node('figure', '', selected ? 'chosen' : '');
        if (option.image) {
          const url = '/api/designs/' + [selection.id, selection.version, selection.revision, 'directions', index].join('/');
          const zoom = button('', () => {
            $('design-preview-title').textContent = option.name;
            const large = node('img');
            large.alt = option.focus;
            large.src = url;
            const controls = $('design-preview-controls');
            controls.replaceChildren(button('适应窗口', () => large.classList.remove('actual-size')),
              button('原始尺寸', () => large.classList.add('actual-size')));
            if (canChoose) controls.append(chooseButton(selection, option));
            $('design-preview-content').replaceChildren(large);
            previewDialog.showModal();
          }, 'direction-zoom');
          const thumb = node('img');
          thumb.src = url;
          thumb.alt = '放大查看' + option.name;
          thumb.loading = 'lazy';
          zoom.append(thumb);
          card.append(zoom);
        }
        const caption = node('figcaption');
        caption.append(node('strong', (selected ? '已选 · ' : '') + option.name), node('p', option.focus));
        if (canChoose) caption.append(chooseButton(selection, option));
        card.append(caption);
        strip.append(card);
      });
      region.append(strip);
      if (rev.direction) region.append(node('p', rev.direction.reason));
      else if (canChoose) region.append(node('p', '选定后，草稿切换到该方案。也可以在会话中告诉 AI 你希望保留和修改的部分。'));
      else if (choices.length >= 2) region.append(node('p', '当前草稿还有未存入方案的修改，请让 AI 先保存当前方案。'));
    }
    if (rev.review) {
      const review = node('details', '', 'visual-review');
      review.append(node('summary', rev.review.pass ? '查看视觉评审记录' : '评审提出修改意见'));
      for (const [field, label] of Object.entries({
        intent: '设计目标', observation: '画面观察', decision: '取舍与修改', motion: '动态体验', similarityReason: '相似页面说明'
      })) {
        if (rev.review[field]) review.append(node('strong', label), node('p', rev.review[field]));
      }
      region.append(review);
    }
    return region;
  }

  function render(items, enabled, hasQuery) {
    $('add-design').disabled = !enabled;
    $('result-count').textContent = items.length + ' 套';
    const root = $('result-list');
    root.replaceChildren();
    if (!enabled || !items.length) {
      root.append(node('div', !enabled ? '请先选择项目。' : hasQuery ? '没有匹配的设计。'
        : '当前项目还没有设计结果。可以新增设计，或在会话里让 AI 创建。', 'result-empty'));
      return;
    }
    for (const item of items) {
      const version = item[versions.get(item.id)] ? versions.get(item.id) : versionFor(item);
      const rev = item[version];
      const selection = selectionFor(item, version);
      const container = node('article', '', 'result-set');
      const title = node('div');
      const heading = node('h3', item.title);
      title.append(node('span', item.kind === 'svg' ? 'SVG 画板集' : '静态站点', 'pill'), heading);
      if (item.summary) title.append(node('p', item.summary));
      const actions = node('div', '', 'design-actions');
      if (item.draft && item.delivered) {
        const selector = node('select');
        selector.setAttribute('aria-label', '查看版本');
        selector.add(new Option('已交付版本', 'delivered'));
        selector.add(new Option('草稿', 'draft'));
        selector.value = version;
        selector.onchange = () => void applyVersions(item, selector.value);
        actions.append(selector);
      } else {
        actions.append(node('span', version === 'draft' ? '草稿' : '已交付', 'pill'));
      }
      actions.append(chatAction('让 AI 修改', selection, 'edit'));
      if (version === 'draft') {
        actions.append(button('添加文件', () => beginImport(item, version)));
        if (item.delivered) actions.append(button('删除草稿', report(() => remove(selection, 'draft', item.title + '的草稿'))));
      }
      actions.append(button('删除整套', report(() => remove(selection, 'design', item.title)), 'edit danger'));
      const head = node('header', '', 'result-set-head');
      head.append(title, actions);
      container.append(head);
      if (rev.candidates || rev.direction || rev.review) container.append(comparison(rev, selection));
      if (item.kind === 'svg') {
        const list = node('div', '', 'result-pages');
        for (const board of rev.boards) {
          const selected = selectionFor(item, version, board.id);
          const card = node('div', '', 'result-page');
          const image = node('img', '', 'board-thumbnail');
          image.src = svgUrl(selected);
          image.alt = board.title;
          image.loading = 'lazy';
          const body = node('div', '', 'result-body');
          body.append(node('h4', board.title));
          if (board.variant || board.group) body.append(node('p', [board.group, board.variant].filter(Boolean).join(' · ')));
          const menu = node('div', '', 'design-actions');
          menu.append(button('预览', () => openBoard(item, version, board)));
          if (version === 'draft') menu.append(button('删除', report(() => remove(selected, 'board', board.title))));
          body.append(menu);
          card.append(image, body);
          list.append(card);
        }
        if (!rev.boards.length) list.append(node('p', '草稿还没有画板。'));
        container.append(list);
      } else {
        const routes = rev.files.filter(file => htmlPath(file.path));
        container.append(node('p', routes.length + ' 个页面 · ' + rev.files.length + ' 个文件', 'site-count'));
        const routeList = node('div', '', 'site-routes');
        for (const { path } of routes) {
          routeList.append(button((path === rev.entry ? '入口 · ' : '') + path, report(() => openSite(item, version, path))));
        }
        if (!routes.length) routeList.append(node('p', '保存 HTML 后即可预览。'));
        const files = node('details', '', 'site-files');
        files.append(node('summary', '文件清单'));
        for (const file of rev.files) files.append(node('code', file.path));
        container.append(routeList, files);
      }
      root.append(container);
    }
  }

  async function refresh(force = false) {
    const current = ++sequence;
    const query = $('design-search').value.trim();
    const filter = $('design-kind-filter').value;
    try {
      const context = await request('/api/context');
      const enabled = context.kind === 'project';
      const { designs } = enabled ? await request('/api/designs?' + new URLSearchParams({ q: query, kind: filter })) : { designs: [] };
      if (current !== sequence) return;
      const projection = JSON.stringify({ enabled, query, filter, designs });
      if (!force && projection === lastProjection) return;
      lastProjection = projection;
      render(designs, enabled, !!(query || filter));
    } catch (error) { if (current === sequence) notice(error.message, true); }
  }

  function encoded(file) {
    return new Promise((resolve, reject) => {
      const reader = new FileReader();
      reader.onerror = () => reject(new Error('无法读取 ' + file.name));
      reader.onload = () => resolve(String(reader.result).split(',')[1]);
      reader.readAsDataURL(file);
    });
  }

  importForm.onsubmit = async event => {
    event.preventDefault();
    const error = $('design-import-error');
    const save = $('design-import-save');
    const kind = $('design-kind').value;
    const entry = $('site-entry').value;
    const files = [...$(kind === 'svg' ? 'board-import' : 'site-import').files];
    const allowed = /\.(html|css|js|mjs|json|svg|png|jpe?g|webp|gif|avif|ico|woff2?)$/i;
    const selected = files.filter(file => allowed.test(file.name));
    error.hidden = true;
    save.disabled = true;
    try {
      if (!selected.length || selected.length > 400 || selected.some(file => file.size > 1_000_000)
        || selected.reduce((sum, file) => sum + file.size, 0) > 50_000_000) {
        throw new Error('请选择合计不超过 50 MB、单个不超过 1 MB 的设计文件。');
      }
      const input = kind === 'svg' ? await Promise.all(selected.filter(file => !importedBoards.has(file)).map(async file => ({
        file, board: { title: file.name.replace(/\.svg$/i, '').slice(0, 160), mode: 'add', svg: await file.text() }
      }))) : selected.map(file => ({ file, path: file.webkitRelativePath.split('/').slice(1).join('/') || file.name }));
      if (kind === 'static-site' && !importTarget && !input.some(file => file.path === entry)) {
        throw new Error('所选文件夹里没有指定的站点入口。');
      }
      let binding = importTarget ?? (await post('create', { title: $('design-title').value, kind })).binding;
      importTarget = binding;
      $('design-title').disabled = true;
      $('design-kind').disabled = true;
      if (kind === 'svg') {
        for (const { file, board } of input) {
          binding = (await post('board', { selection: binding, board })).binding;
          importTarget = binding;
          importedBoards.add(file);
        }
      } else {
        for (let start = 0; start < input.length; start += 4) {
          const changes = await Promise.all(input.slice(start, start + 4).map(async ({ file, path }) => ({
            op: 'write', path, ...(/\.(html|css|js|mjs|json|svg)$/i.test(path)
              ? { text: await file.text() } : { base64: await encoded(file) })
          })));
          binding = (await post('files', { selection: binding, batch: { changes, entry } })).binding;
          importTarget = binding;
        }
      }
      versions.set(binding.id, 'draft');
      importDialog.close();
      await refresh(true);
    } catch (problem) {
      error.textContent = problem.message;
      error.hidden = false;
      await refresh();
    } finally {
      save.disabled = false;
      if (closeRequested) { importDialog.close(); closeRequested = false; }
    }
  };

  $('design-kind').onchange = updateImportKind;
  $('add-design').onclick = () => beginImport();
  $('design-search').oninput = () => {
    clearTimeout(searchTimer);
    searchTimer = setTimeout(() => void refresh(), 150);
  };
  $('design-kind-filter').onchange = () => void refresh();
  $('design-refresh').onclick = () => void refresh(true);
  for (const control of document.querySelectorAll('[data-close]')) control.onclick = () => {
    if (control.dataset.close === 'design-import' && $('design-import-save').disabled) closeRequested = true;
    else $(control.dataset.close).close();
  };
  importDialog.addEventListener('cancel', event => { if ($('design-import-save').disabled) event.preventDefault(); });
  previewDialog.addEventListener('close', () => {
    previewSequence++;
    $('design-preview-content').replaceChildren();
    const previous = currentPreview;
    currentPreview = undefined;
    void closeGrant(previous);
  });
  window.addEventListener('focus', () => void refresh());
  window.addEventListener('hashchange', () => {
    if (location.hash !== '#library') void refresh();
  });
  setInterval(() => {
    if (!document.hidden && !$('results-page').hidden) void refresh();
  }, 4_000);
  void refresh();
}
