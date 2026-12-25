import { createAgentClientMessageId } from '../../services/agent-team-service'
import { deviceIdentityStore } from '../../security/device-identity'
import { ApiError } from '../../services/api-client'
import { conversationService, type ChangeReceipt } from '../../services/conversation-service'
import { sessionStore } from '../../stores/session-store'
import { deviceSelectionStore } from '../../stores/device-selection-store'
import type { TaskView } from './task-view'

type DatasetEvent = WechatMiniprogram.TouchEvent
type RevisionPage = {
  data: {
    input: string, submitting: boolean, canDispatch: boolean, dispatchRevision: boolean,
    taskPanelTasks: TaskView[], reviewTaskId: string
  }
  pendingKey: string
  revisionTarget?: TaskView['revision']
  deviceId: string
  conversationId: string
  pageDisposed: boolean
  setData(update: Record<string, unknown>): void
}

type PendingChange = {
  operation: string
  target: string
  digest: string
  source: string
  versions: string[]
  mode: string
}

function bindPage<T>(actions: T & ThisType<T & RevisionPage>): T { return actions }

export const revisionActions = bindPage({
  requestRevision(event: DatasetEvent) {
    if (this.data.submitting) return
    const task = this.data.taskPanelTasks.find(item => item.id === event.currentTarget.dataset.taskId)
    if (!task?.can_request_revision) return
    this.revisionTarget = task.revision
    this.setData({ hasChangeReceipt: !!wx.getStorageSync(this.changeKey(task.id)), reviewTaskId: task.id, reviewTaskTitle: task.title, taskPanelVisible: false, handoffStatus: '',
      reviewVersion: task.revision?.expected_requirement_version || '', canDispatch: task.revision?.can_dispatch === true,
      actionError: task.revision ? '' : '请升级电脑端与转发服务后再提交。', dispatchRevision: false })
  },

  toggleRevisionMode() {
    if (this.data.canDispatch && !this.data.submitting)
      this.setData({ dispatchRevision: !this.data.dispatchRevision })
  },

  changeKey(task = '') {
    const key = this.pendingKey + '.changes.v2'
    return task ? key + '.' + deviceIdentityStore.bodyDigest(task) : key
  },

  changeScopeMatches() {
    const scope = [sessionStore.user()?.id, sessionStore.clientSessionId(), deviceSelectionStore.get(), this.conversationId]
    return this.pendingKey === 'chatos.handoff.v1.' + deviceIdentityStore.bodyDigest(JSON.stringify(scope)) &&
      this.deviceId === deviceSelectionStore.get() && !this.pageDisposed
  },

  acceptChange(pending: PendingChange, receipt: ChangeReceipt) {
    const stages = { recorded: '已记录，等待桌面处理', queued: '已交给原负责人排队', applied: '已开始按新要求执行',
      superseded: '已被后续要求取代', cancelled: '已取消' }
    if (receipt.operation_id !== pending.operation || receipt.target_id !== pending.target ||
        !stages[receipt.state] || !this.changeScopeMatches() ||
        (this.data.reviewTaskId && this.data.reviewTaskId !== pending.target) ||
        wx.getStorageSync<PendingChange>(this.changeKey(this.data.reviewTaskId))?.operation !== pending.operation) throw Error('回执不匹配')
    const revision = this.revisionTarget
    const same = revision && this.data.reviewTaskId === pending.target && revision.source_message_id === pending.source &&
      pending.mode === (this.data.dispatchRevision && revision.can_dispatch ? 'dispatch' : 'record') &&
      pending.versions[0] === revision.expected_task_version && pending.versions[1] === revision.expected_requirement_version &&
      pending.versions[2] === revision.expected_review_id && pending.digest === this.intentDigest(this.data.input.trim())
    this.setData({ hasChangeReceipt: true, handoffStatus: '要求第 ' + receipt.requirement_version + ' 版 · ' + stages[receipt.state],
      ...(same ? { input: '', canSend: false, reviewTaskId: '', reviewTaskTitle: '', actionError: '' } : {}) })
  },

  async checkChangeReceipt() {
    if (this.data.submitting || !this.changeScopeMatches()) return
    const key = this.changeKey(this.data.reviewTaskId)
    const pending = wx.getStorageSync<PendingChange>(key)
    if (!pending) return
    this.setData({ hasChangeReceipt: true })
    try {
      const result = await conversationService.changeReceipt(this.deviceId, this.conversationId, pending.target,
        pending.operation, pending.source)
      if (!this.data.submitting && key === this.changeKey(this.data.reviewTaskId)) this.acceptChange(pending, result)
    } catch {
      if (this.changeScopeMatches() && !this.data.submitting && key === this.changeKey(this.data.reviewTaskId))
        this.setData({ handoffStatus: '变更尚未确认。请重新核对原任务，未自动重发。' })
    }
  },

  async submitRevision(input: string) {
    const target = this.data.reviewTaskId
    const revision = this.revisionTarget
    if (!revision || !this.changeScopeMatches()) {
      this.setData({ actionError: '请升级或重新选择原设备和任务，草稿已保留。' })
      return
    }
    if (input.length > 4000) {
      this.setData({ actionError: '变更说明最多 4000 个字符。' })
      return
    }
    const { source_message_id: source, expected_task_version, expected_requirement_version, expected_review_id } = revision
    const versions = [expected_task_version, expected_requirement_version, expected_review_id]
    const mode = this.data.dispatchRevision && revision.can_dispatch ? 'dispatch' : 'record'
    const digest = this.intentDigest(input)
    this.setData({ submitting: true, actionError: '' })
    try {
      const old = wx.getStorageSync<PendingChange>(this.changeKey(target))
      const same = old && old.digest === digest && old.target === target && old.source === source &&
        old.mode === mode && JSON.stringify(old.versions) === JSON.stringify(versions)
      const operation = same ? old.operation : createAgentClientMessageId()
      const pending = { target, operation, source, versions, digest, mode }
      // Preserve each task's retry identity when another card is opened.
      wx.setStorageSync(this.changeKey(target), pending)
      wx.setStorageSync(this.changeKey(), pending)
      this.setData({ hasChangeReceipt: true })
      const receipt = await conversationService.changeTask(this.deviceId, this.conversationId, target, {
        operation_id: operation, source_message_id: source, expected_task_version,
        expected_requirement_version, expected_review_id, content: input, mode,
      })
      this.acceptChange(pending, receipt)
    } catch (error) {
      if (error instanceof ApiError && error.statusCode === 409) {
        this.revisionTarget = undefined
        this.setData({ handoffStatus: '版本冲突。请重新打开原任务核对最新要求，草稿已保留。' })
      } else {
        this.setData({ handoffStatus: '变更尚未确认，请查看回执。未发送普通消息。' })
      }
    } finally {
      this.setData({ submitting: false })
    }
  },

  clearRevision() {
    if (this.data.submitting) return
    this.revisionTarget = undefined
    this.setData({ reviewTaskId: '', reviewTaskTitle: '', handoffStatus: '', hasChangeReceipt: !!wx.getStorageSync(this.changeKey()) })
  },

  intentDigest(input: string) {
    return deviceIdentityStore.bodyDigest(JSON.stringify([this.data.reviewTaskId, input]))
  },
})
