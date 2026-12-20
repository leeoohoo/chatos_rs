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
    'api-client': { apiRequest: post, ApiError },
    'device-identity': { deviceIdentityStore: { bodyDigest: value => 'test-' + value } },
    'approval-service': { approvalService: { resolve: (device, id, decision) => post({ device, id, decision }) } },
    'agent-team-service': { createAgentClientMessageId: () => 'uuid-' + ++serial },
    'companion-list-cache': { companionListCache: { invalidateResources() {} } },
    'index': { parseMarkdown: () => [] },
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
  load('pages/conversation-detail/index')
  const page = Object.assign(definition, {
    deviceId: 'mac', conversationId: 'c', pendingKey: 'key',
    setData(update) { Object.assign(this.data, update) },
    scrollToBottom() {}, async refreshApprovals() {}, schedulePostSendReconciliation() {}, retryConnection() {},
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

test('retries use the same target, and double taps do not duplicate submissions', async () => {
  const posts = []
  const { page } = pageFixture(async req => {
    posts.push(req)
    if (posts.length === 1) throw Error('offline')
    return { accepted: true, message_id: 'receipt' }
  })
  page.setData({ taskPanelTasks: [{id: 'csv', title: 'CSV', can_request_revision: true}] })
  page.requestRevision({ currentTarget: { dataset: {taskId: 'csv'} } })
  await page.submitMessage()
  await Promise.all([page.submitMessage(), page.submitMessage()])
  assert.equal(posts.length, 2)
  assert.equal(posts[0].data.review_task_id, 'csv')
  assert.equal(posts[0].data.turn_id, 'turn-a')
  assert.equal(posts[0].data.client_message_id, posts[1].data.client_message_id)
  assert.match(posts[1].data.content, /CSV.*\n去掉电话/)
  assert.equal(page.data.messages[0].id, 'receipt')
  assert.equal(page.pendingHandoff, undefined)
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
