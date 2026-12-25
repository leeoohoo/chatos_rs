const test = require('node:test')
const assert = require('node:assert/strict')
const { transformSync } = require('esbuild')
const fs = require('node:fs')
const path = require('node:path')
const vm = require('node:vm')

// Exercise the page and actual request builder without a live account or a relay.
function pageFixture(post, saved = new Map()) {
  let definition
  let serial = 0
  class ApiError extends Error { statusCode = 409 }
  const wx = {
    showModal: async () => ({ confirm: false }),
    setStorageSync: (k, v) => saved.set(k, v),
    getStorageSync: k => saved.get(k),
    removeStorageSync: k => saved.delete(k),
  }
  const mocks = {
    'session-store': { sessionStore: { user: () => ({ id: 'user' }), clientSessionId: () => 'session' } },
    'device-selection-store': { deviceSelectionStore: { get: () => 'mac' } },
    'api-client': { apiRequest: post, ApiError },
    'device-identity': { deviceIdentityStore: { bodyDigest: value => 'test-' + value } },
    'approval-service': { approvalService: { resolve: (device, id, decision) => post({ device, id, decision }) } },
    'agent-team-service': { createAgentClientMessageId: () => 'uuid-' + ++serial },
    'companion-list-cache': { companionListCache: { invalidateResources() {} } },
    'index': { parseMarkdown: () => [] },
    presentation: { messageText: text => text },
  }
  function load(file) {
    const source = fs.readFileSync(path.join(__dirname, '../miniprogram', file + '.ts'), 'utf8')
    const { code } = transformSync(source, { loader: 'ts', format: 'cjs' })
    const module = { exports: {} }
    vm.runInNewContext(code, {
      module, exports: module.exports, wx, Page: page => { definition = page },
      require: name => mocks[path.basename(name)] || {},
    })
    return module.exports
  }
  mocks.handoff = load('utils/handoff')
  mocks['conversation-service'] = load('services/conversation-service')
  mocks['revision-actions'] = load('pages/conversation-detail/revision-actions')
  load('pages/conversation-detail/index')
  const page = Object.assign(definition, {
    deviceId: 'mac', conversationId: 'c', pendingKey: 'key',
    setData(update) { Object.assign(this.data, update) },
    scrollToBottom() {}, async refreshRuntime() {}, async refreshPrompts() {}, async refreshApprovals() {}, schedulePostSendReconciliation() {}, retryConnection() {},
  })
  page.setData({ input: '去掉电话', loading: false, error: '', activeTurnId: 'turn-a', canSend: true })
  return { page, ApiError }
}

test('guidance conflict keeps draft and never silently starts a new turn', async () => {
  const posts = []
  const { page, ApiError } = pageFixture(async req => { posts.push(req); throw new ApiError('conflict') })
  await page.submitMessage()
  assert.equal(page.data.input, '去掉电话')
  assert.equal(page.data.messages.length, 0)
  page.setData({ activeTurnId: '' })
  await page.submitMessage()
  assert.equal(posts.length, 1)
  assert.match(posts[0].path, /guidance$/)
})

test('a legacy task card cannot send a revision into an unrelated active turn', async () => {
  const posts = []
  const { page } = pageFixture(async req => posts.push(req))
  page.setData({ taskPanelTasks: [{id: 'csv', title: 'CSV', can_request_revision: true}] })
  page.requestRevision({ currentTarget: { dataset: {taskId: 'csv'} } })
  await page.submitMessage()
  page.setData({ activeTurnId: '' })
  await page.submitMessage()
  assert.equal(posts.length, 0)
  assert.equal(page.data.input, '去掉电话')
  assert.match(page.data.actionError, /升级/)
})

test('history resolves a lost response without retry or deleting a different draft', async () => {
  const saved = new Map()
  let count = 0
  const {page} = pageFixture(async () => { count++; throw Error('timeout') }, saved)
  page.setData({ activeTurnId: '' })
  await page.submitMessage()
  const pending = saved.get('key')
  assert.equal(pending.turnId, pending.clientMessageId)
  page.setData({ input: '新草稿' })
  page.checkReceipt([{ role: 'user', id: 'message_companion_' + pending.clientMessageId }])
  assert.equal(page.data.input, '新草稿')
  assert.equal(count, 1)
  assert.equal(saved.size, 0)
})

test('offline device blocks submission until reconciliation', async () => {
  let called = false
  const {page} = pageFixture(async () => { called = true })
  page.setData({disconnected: true})
  await page.submitMessage()
  assert.equal(called, false)
  assert.equal(page.data.input, '去掉电话')
})

test('decline and stop go to the selected desktop and active turn', async () => {
  const calls = []
  const {page} = pageFixture(async request => { calls.push(request); return {success: true} })
  await page.performResolveApproval('approval-1', 'decline')
  await Promise.all([page.stopTurn(), page.stopTurn()])
  assert.equal(calls.length, 2)
  assert.equal(calls[0].decision, 'decline')
  assert.equal(calls[0].device, 'mac')
  assert.equal(calls[0].id, 'approval-1')
  assert.match(calls[1].path, /devices\/mac\/conversations\/c\/stop$/)
  assert.equal(calls[1].data.turn_id, 'turn-a')
  assert.equal(page.data.activeTurnId, '')
})

function history(start, end) {
  const items = Array.from({ length: end - start + 1 }, (_, i) => {
    const n = start + i
    return { id: 'm' + n, role: n % 2 ? 'user' : 'assistant', content: 'v' + n, sequence_no: n }
  })
  return { items, has_more: start > 1, next_before: start > 1 ? String(start) : undefined }
}

test('reconnect fills an uneven gap and preserves the exhausted older cursor', async () => {
  const pages = [history(21, 30), history(1, 20), history(61, 71), history(43, 60), history(29, 42)]
  const paths = []
  const {page} = pageFixture(async request => { paths.push(request.path); return pages.shift() })
  await page.reconcile()
  await page.loadOlder()
  assert.equal(page.data.hasMore, false)
  await page.reconcile()
  assert.equal(page.data.hasMore, true)
  await page.loadOlder()
  assert.equal(page.data.hasMore, false)
  assert.match(paths[3], /before=61$/)
  assert.match(paths[4], /before=43$/)
  assert.deepEqual(Array.from(page.data.messages, item => item.id), history(1, 71).items.map(item => item.id))
})

test('older page confirms a lost response and keeps a newer draft', async () => {
  const saved = new Map()
  const older = history(1, 19)
  const pages = [history(20, 30), older]
  const {page} = pageFixture(async request => {
    if (request.method === 'POST') throw Error('timeout')
    return pages.shift()
  }, saved)
  await page.submitMessage()
  older.items[0].id = 'message_companion_' + page.pendingHandoff.clientMessageId
  page.setData({input: '新草稿'})
  await page.reconcile()
  await page.loadOlder()
  assert.equal(page.pendingHandoff, undefined)
  assert.equal(saved.size, 0)
  assert.equal(page.data.input, '新草稿')
  assert.equal(page.data.actionError, '')
})

test('a receipt arriving during submission is matched after timeout', async () => {
  let rejectPost
  const {page} = pageFixture(() => new Promise((_, reject) => { rejectPost = reject }))
  const sending = page.submitMessage()
  const receipt = { role: 'user', id: 'message_companion_' + page.pendingHandoff.clientMessageId }
  page.setData({messages: [...page.data.messages, receipt], input: '另一条消息'})
  rejectPost(Error('timeout'))
  await sending
  assert.equal(page.pendingHandoff, undefined)
  assert.equal(page.data.input, '另一条消息')
  assert.equal(page.data.messages.length, 1)
})

test('history returning before the send ack leaves one authoritative row', async () => {
  let accept
  const { page } = pageFixture(async request => {
    if (request.method === 'POST') return new Promise(resolve => { accept = resolve })
    return {
      items: [{ role: 'user', id: 'message_companion_uuid-1', content: '去掉电话', sequence_no: 5 }],
      has_more: false,
    }
  })
  const sending = page.submitMessage()
  await page.reconcile()
  accept({ accepted: true, message_id: 'message_companion_uuid-1' })
  await sending
  assert.deepEqual(Array.from(page.data.messages, m => m.id), ['message_companion_uuid-1'])
  assert.equal(page.data.messages[0].sequence_no, 5)
})

function selectChange(page) {
  page.pendingKey = 'chatos.handoff.v1.test-' + JSON.stringify(['user','session','mac','c'])
  page.setData({ taskPanelTasks: [{id:'csv',title:'CSV',can_request_revision:true,revision:{
    expected_task_version:'9223372036854775807',expected_review_id:'0',expected_requirement_version:'2',
    source_message_id:'message-a', can_dispatch:true,
  }}], activeTurnId:'turn-b' })
  page.requestRevision({ currentTarget: { dataset: {taskId: 'csv'} } })
}
test('changes pin A and never use active B or a new turn on retries and double taps', async () => {
  const posts = []
  const {page} = pageFixture(async req => {
    posts.push(req)
    if (posts.length === 1) throw Error('offline')
    return {target_id:'csv', operation_id:req.data.operation_id, state:'queued', requirement_version:'3'}
  })
  selectChange(page)
  page.toggleRevisionMode()
  await page.submitMessage()
  assert.equal(page.data.input,'去掉电话')
  page.setData({activeTurnId:'turn-c'})
  await Promise.all([page.submitMessage(),page.submitMessage()])
  assert.equal(posts.length,2)
  assert.match(posts[0].path,/conversations\/c\/tasks\/csv\/changes$/)
  assert.equal(posts[0].data.expected_task_version,'9223372036854775807')
  assert.equal(posts[0].data.operation_id,posts[1].data.operation_id)
  assert.equal(posts[1].data.mode,'dispatch')
  assert.equal(posts[1].data.turn_id,undefined)
  assert.equal(page.data.messages.length,0)
  assert.equal(page.data.activeTurnId,'turn-c')
  assert.equal(page.data.input,'')
})
test('reopening checks a lost change receipt without posting again', async () => {
  const saved = new Map()
  const {page} = pageFixture(async () => {throw Error('timeout')},saved)
  selectChange(page)
  await page.submitMessage()
  const resumed = pageFixture(async req => {
    assert.match(req.path,/tasks\/csv\/changes\/uuid-1\?source_message_id=message-a$/)
    assert.notEqual(req.method,'POST')
    return {target_id:'csv',operation_id:'uuid-1',state:'recorded',requirement_version:'3'}
  },saved).page
  resumed.pendingKey=page.pendingKey
  resumed.setData({input:'另一条消息'})
  await resumed.checkChangeReceipt()
  assert.match(resumed.data.handoffStatus,/已记录/)
  assert.equal(resumed.data.input,'另一条消息')
})
test('a conflict keeps the draft and requires an explicit refresh of the target', async () => {
  let count=0
  const {page,ApiError}=pageFixture(async () => { count++; throw new ApiError('conflict') })
  selectChange(page)
  await page.submitMessage()
  await page.submitMessage()
  assert.equal(count,1)
  assert.equal(page.data.input,'去掉电话')
  assert.equal(page.data.reviewTaskId,'csv')
})

test('switching cards preserves each operation and an older receipt cannot clear a new draft', async () => {
  const calls = []
  const { page } = pageFixture(async req => {
    if (req.method === 'POST') { calls.push(req.data.operation_id); throw Error('offline') }
    assert.match(req.path, /tasks\/csv\/changes\/uuid-1\?/)
    return {target_id:'csv',operation_id:'uuid-1',state:'queued',requirement_version:'3'}
  })
  selectChange(page)
  await page.submitMessage()
  page.data.taskPanelTasks[0].id = 'other'
  page.requestRevision({ currentTarget: { dataset: {taskId: 'other'} } })
  await page.submitMessage()
  selectChange(page)
  await page.submitMessage()
  assert.deepEqual(calls, ['uuid-1', 'uuid-2', 'uuid-1'])
  page.toggleRevisionMode()
  await page.checkChangeReceipt()
  assert.match(page.data.handoffStatus, /排队/)
  assert.equal(page.data.input, '去掉电话')
  page.toggleRevisionMode()
  page.revisionTarget.expected_requirement_version = '3'
  await page.checkChangeReceipt()
  assert.equal(page.data.input, '去掉电话')
})
