import { approvalView, type ApprovalView } from './approval-view'
import { taskView, type TaskView } from './task-view'
import { createAgentClientMessageId } from '../../services/agent-team-service'
import { deviceIdentityStore } from '../../security/device-identity'
import { matchesReceipt, needsRetarget, prepareHandoff, type PendingHandoff } from '../../utils/handoff'
import type {
  AskUserPromptRecord,
  Conversation,
  ConversationMessage,
} from '../../models/api'
import { parseMarkdown } from '../../components/markdown-view/index'
import { ApiError } from '../../services/api-client'
import { approvalService } from '../../services/approval-service'
import { askUserService } from '../../services/ask-user-service'
import { companionListCache } from '../../services/companion-list-cache'
import { conversationService, type ChangeReceipt } from '../../services/conversation-service'
import { sessionStore } from '../../stores/session-store'
import { deviceSelectionStore } from '../../stores/device-selection-store'
import { promptView, type AskUserPromptView } from '../../utils/ask-user'
import { messageText } from '../../utils/presentation'

type PendingChange = {
  operation: string
  target: string
  digest: string
  source: string
  versions: string[]
  mode: string
}

type MarkdownNode = ReturnType<typeof parseMarkdown>[number]

type MessageView = ConversationMessage & {
  text: string
  markdownNodes: MarkdownNode[]
  isUser: boolean
  isAssistant: boolean
  pending?: boolean
  canInspectTask: boolean
}

type InputEvent = WechatMiniprogram.CustomEvent<{ value: string }>
type DatasetEvent = WechatMiniprogram.TouchEvent

const LOCAL_RECONCILE_INTERVAL_MS = 3_000

function messageView(message: ConversationMessage, previous?: MessageView): MessageView {
  const text = messageText(message.content)
  const canReuse = previous
    && !previous.pending
    && previous.role === message.role
    && previous.content === message.content
    && previous.revision === message.revision
    && previous.sequence_no === message.sequence_no
    && previous.message_mode === message.message_mode
    && previous.message_source === message.message_source
    && previous.task_id === message.task_id
    && previous.created_at === message.created_at
  if (canReuse) return previous
  return {
    ...message,
    text,
    markdownNodes: previous?.text === text ? previous.markdownNodes : parseMarkdown(text),
    isUser: message.role === 'user',
    isAssistant: message.role === 'assistant',
    canInspectTask:
      message.role === 'assistant' &&
      message.message_mode === 'local_task_callback' &&
      Boolean(message.task_id),
  }
}

function messageViews(messages: ConversationMessage[], existing: MessageView[]): MessageView[] {
  const existingById = new Map(existing.map((message) => [message.id, message]))
  return messages.map((message) => messageView(message, existingById.get(message.id)))
}

function sameMessageSequence(left: MessageView[], right: MessageView[]): boolean {
  return left.length === right.length && left.every((message, index) => message === right[index])
}

function sameData(left: unknown, right: unknown): boolean {
  if (left === right) return true
  try {
    return JSON.stringify(left) === JSON.stringify(right)
  } catch {
    return false
  }
}

function dedupeMessages(messages: MessageView[]): MessageView[] {
  const seen = new Set<string>()
  return messages.filter((message) => {
    if (seen.has(message.id)) return false
    seen.add(message.id)
    return true
  })
}

function mergeReconciledMessages(
  existing: MessageView[],
  authoritative: MessageView[],
): MessageView[] {
  const authoritativeIds = new Set(authoritative.map((message) => message.id))
  const retained = existing.filter(
    (message) => !message.pending && !authoritativeIds.has(message.id),
  )
  const optimistic = existing.filter(
    (message) => message.pending && !authoritativeIds.has(message.id),
  )
  const confirmed = dedupeMessages([...retained, ...authoritative])
  confirmed.sort((a, b) => (a.sequence_no ?? Number.MAX_SAFE_INTEGER) - (b.sequence_no ?? Number.MAX_SAFE_INTEGER))
  return [...confirmed, ...optimistic]
}

Page({
  data: {
    conversation: undefined as Conversation | undefined,
    messages: [] as MessageView[],
    prompts: [] as AskUserPromptView[],
    approvals: [] as ApprovalView[],
    taskPanelVisible: false,
    taskPanelTitle: '任务详情',
    taskPanelTasks: [] as TaskView[],
    taskPanelLoading: false,
    taskPanelError: '',
    loadingTaskMessageId: '',
    input: '',
    canSend: false,
    loading: true,
    loadingOlder: false,
    hasMore: false,
    error: '',
    actionError: '',
    submitting: false,
    stopping: false,
    activeTurnId: '',
    disconnected: false,
    handoffStatus: '',
    reviewTaskId: '',
    reviewVersion: '',
    canDispatch: false,
    dispatchRevision: false,
    hasChangeReceipt: false,
    reviewTaskTitle: '',
    scrollTarget: 'timeline-bottom',
    keyboardHeight: 0,
  },

  conversationId: '',
  deviceId: '',
  nextBefore: undefined as string | undefined,
  // Keep the oldest-history cursor independent of gaps above it. Multiple
  // disconnects may create another gap while the previous one is being filled.
  gaps: [] as Array<{ before: string, anchor: string }>,
  promptRecords: [] as AskUserPromptRecord[],
  promptValues: {} as Record<string, Record<string, string>>,
  promptSelections: {} as Record<string, string[]>,
  submittingPromptIds: [] as string[],
  reconcileTimer: undefined as ReturnType<typeof setTimeout> | undefined,
  postSendTimers: [] as Array<ReturnType<typeof setTimeout>>,
  keyboardListener: undefined as ((result: { height: number }) => void) | undefined,
  interventionTimer: undefined as ReturnType<typeof setInterval> | undefined,
  refreshingRuntime: false,
  refreshingPrompts: false,
  refreshingApprovals: false,
  reconciling: false,
  reconcileFailures: 0,
  revisionTarget: undefined as TaskView['revision'],
  pendingKey: '',
  pendingHandoff: undefined as PendingHandoff | undefined,
  runtimeEpoch: 0,
  nextReconcileAt: 0,
  resolvingApprovalIds: [] as string[],
  pageDisposed: false,

  async onLoad(query: Record<string, string | undefined>) {
    this.pageDisposed = false
    await getApp<IAppOption>().authReady
    if (this.pageDisposed) return
    if (!sessionStore.hasToken()) {
      wx.reLaunch({ url: '/pages/bind/index' })
      return
    }
    this.conversationId = decodeURIComponent(query.id ?? '').trim()
    this.deviceId = deviceSelectionStore.get() ?? ''
    if (!this.conversationId) {
      this.setData({ loading: false, error: '会话参数无效' })
      return
    }
    if (!this.deviceId) {
      this.setData({ loading: false, error: '请先选择一台已配对电脑' })
      return
    }
    const scope = [sessionStore.user()?.id, sessionStore.clientSessionId(), this.deviceId, this.conversationId]
    this.pendingKey = 'chatos.handoff.v1.' + deviceIdentityStore.bodyDigest(JSON.stringify(scope))
    this.pendingHandoff = wx.getStorageSync<PendingHandoff>(this.pendingKey) || undefined
    if (this.pendingHandoff) this.setData({ handoffStatus: '上次发送尚未确认，正在核对电脑记录。' })
    this.keyboardListener = ({ height }) => this.setData({ keyboardHeight: height })
    wx.onKeyboardHeightChange(this.keyboardListener)
    if (this.conversationId) this.startInterventionPolling()
    void this.loadInitial()
    void this.checkChangeReceipt()
  },

  onShow() {
    if (this.conversationId && !this.data.loading) {
      void this.reconcile()
    }
    if (this.conversationId) this.startInterventionPolling()
  },

  onHide() {
    this.stopInterventionPolling()
  },

  onUnload() {
    this.pageDisposed = true
    if (this.reconcileTimer) clearTimeout(this.reconcileTimer)
    this.postSendTimers.forEach((timer) => clearTimeout(timer))
    if (this.keyboardListener) wx.offKeyboardHeightChange(this.keyboardListener)
    this.stopInterventionPolling()
  },

  async loadInitial() {
    this.setData({ loading: true, error: '' })
    try {
      const [conversation, history] = await Promise.all([
        conversationService.get(this.deviceId, this.conversationId),
        conversationService.history(this.deviceId, this.conversationId),
      ])
      if (this.pageDisposed) return
      this.checkReceipt(history.items)
      this.nextBefore = history.has_more ? history.next_before : undefined
      this.gaps = []
      this.setData({
        conversation,
        messages: messageViews(history.items, this.data.messages),
        hasMore: history.has_more,
        loading: false,
      }, () => this.scrollToBottom())
      wx.setNavigationBarTitle({ title: conversation.title || '会话' })
      // onLoad starts the intervention poller, including its immediate refresh.
      // Repeating those relay calls here made the cold path issue two identical
      // approval/prompt queries and increased contention on remote devices.
    } catch (error) {
      this.setData({ loading: false, error: error instanceof Error ? error.message : '加载会话失败' })
      return
    }
    try {
      await this.refreshRuntime()
    } catch (error) {
      if (error instanceof ApiError && error.statusCode === 401) {
        wx.reLaunch({ url: '/pages/bind/index' })
      }
    }
  },

  async loadOlder() {
    if (this.reconciling || !this.data.hasMore) return
    await this.fetchOlderPage()
  },

  async fetchOlderPage() {
    const gap = this.gaps[this.gaps.length - 1]
    const before = gap?.before ?? this.nextBefore
    if (!before || this.data.loadingOlder || this.pageDisposed) return
    this.setData({ loadingOlder: true })
    try {
      const history = await conversationService.history(this.deviceId, this.conversationId, before)
      if (this.pageDisposed) return
      this.checkReceipt(history.items)
      const next = history.has_more ? history.next_before : undefined
      if (history.has_more && (!next || next === before)) throw Error('历史游标未更新，请重试')
      if (gap) {
        if (!next) {
          this.gaps = []
          this.nextBefore = undefined
        } else if (history.items.some(message => message.id === gap.anchor)) {
          this.gaps.pop()
        } else {
          gap.before = next
        }
      } else {
        this.nextBefore = next
      }
      this.setData({
        messages: mergeReconciledMessages(this.data.messages, messageViews(history.items, this.data.messages)),
        hasMore: Boolean(this.nextBefore || this.gaps.length),
        loadingOlder: false,
      })
    } catch (error) {
      if (this.pageDisposed) return
      this.setData({
        loadingOlder: false,
        actionError: error instanceof Error ? error.message : '加载更早消息失败',
      })
    }
  },

  checkReceipt(messages: ConversationMessage[]) {
    const pending = this.pendingHandoff
    if (!pending || this.data.submitting || !matchesReceipt(pending, messages)) return
    const sameDraft = this.intentDigest(this.data.input.trim()) === pending.digest
    this.clearPending(pending)
    this.setData({
      ...(sameDraft ? { input: '', canSend: false, reviewTaskId: '', reviewTaskTitle: '' } : {}),
      actionError: '', handoffStatus: '已核对电脑记录，指令已收到，无需重发。',
    })
  },

  clearPending(pending: PendingHandoff) {
    if (this.pendingHandoff?.clientMessageId !== pending.clientMessageId) return
    this.pendingHandoff = undefined
    try {
      if (wx.getStorageSync<PendingHandoff>(this.pendingKey)?.clientMessageId === pending.clientMessageId)
        wx.removeStorageSync(this.pendingKey)
    } catch { /* a later history refresh can still reconcile the receipt */ }
  },

  retryConnection() {
    this.nextReconcileAt = 0
    void this.reconcile()
  },

  async reconcile() {
    if (!this.conversationId || !this.deviceId || this.reconciling || this.data.loadingOlder || Date.now() < this.nextReconcileAt) return
    this.reconciling = true
    try {
      const [history, recoveredConversation] = await Promise.all([
        conversationService.history(this.deviceId, this.conversationId),
        this.data.error
          ? conversationService.get(this.deviceId, this.conversationId)
          : Promise.resolve(undefined),
      ])
      if (this.pageDisposed) return
      this.checkReceipt(history.items)
      const serverMessages = messageViews(history.items, this.data.messages)
      const confirmed = this.data.messages.filter(m => !m.pending && m.sequence_no !== undefined)
      if (!confirmed.length || !history.has_more) {
        this.nextBefore = history.has_more ? history.next_before : undefined
        this.gaps = []
      } else if (history.next_before && serverMessages.length) {
        const known = new Set(confirmed.map(m => m.id))
        if (!serverMessages.some(m => known.has(m.id))) {
          this.gaps.push({ before: history.next_before, anchor: confirmed[confirmed.length - 1].id })
        }
      }
      const messages = mergeReconciledMessages(this.data.messages, serverMessages)
      const messagesChanged = !sameMessageSequence(this.data.messages, messages)
      const hasMore = Boolean(this.nextBefore || this.gaps.length)
      if (messagesChanged || this.data.hasMore !== hasMore || this.data.actionError || recoveredConversation) {
        this.setData({
          ...(messagesChanged ? { messages } : {}),
          ...(this.data.hasMore !== hasMore ? { hasMore } : {}),
          ...(this.data.actionError ? { actionError: '' } : {}),
          ...(recoveredConversation ? { conversation: recoveredConversation, error: '' } : {}),
        })
      }
      if (recoveredConversation) {
        wx.setNavigationBarTitle({ title: recoveredConversation.title || '会话' })
      }
      this.reconcileFailures = 0
      this.nextReconcileAt = 0
      // One bridge page per poll keeps the relay responsive even after a long absence.
      if (this.gaps.length) await this.fetchOlderPage()
      if (this.pageDisposed) return
      if (messagesChanged) this.scrollToBottom()
      void this.refreshRuntime(true)
      void this.refreshPrompts(true)
      void this.refreshApprovals()
    } catch (error) {
      if (error instanceof ApiError && error.statusCode === 401) {
        wx.reLaunch({ url: '/pages/bind/index' })
      } else {
        if (!this.pageDisposed) this.setData({ disconnected: true })
        this.reconcileFailures += 1
        const delay = Math.min(30_000, LOCAL_RECONCILE_INTERVAL_MS * (2 ** Math.min(this.reconcileFailures, 3)))
        this.nextReconcileAt = Date.now() + delay
      }
    } finally {
      this.reconciling = false
    }
  },

  async refreshRuntime(quiet = false) {
    if (this.refreshingRuntime) return
    const epoch = this.runtimeEpoch
    this.refreshingRuntime = true
    try {
      const context = await conversationService.runtimeContext(this.deviceId, this.conversationId)
      if (epoch !== this.runtimeEpoch || this.pageDisposed) return
      if (this.data.disconnected) this.setData({ disconnected: false })
      const turnId = context?.turn_id ?? context?.conversation_turn_id ?? ''
      const activeTurnId = context?.active_in_runtime === true ? turnId : ''
      if (activeTurnId !== this.data.activeTurnId) this.setData({ activeTurnId })
    } catch (error) {
      if (error instanceof ApiError && error.statusCode === 401) {
        wx.reLaunch({ url: '/pages/bind/index' })
      } else {
        if (epoch === this.runtimeEpoch && !this.pageDisposed) this.setData({ disconnected: true })
        if (!quiet) throw error
      }
    } finally {
      this.refreshingRuntime = false
    }
  },

  async refreshPrompts(quiet = false) {
    if (!this.conversationId) return
    if (this.refreshingPrompts) return
    this.refreshingPrompts = true
    try {
      this.promptRecords = (await askUserService.list(this.deviceId, this.conversationId)).filter(
        (prompt) => prompt.status === 'pending',
      )
      this.rebuildPromptViews()
    } catch (error) {
      if (error instanceof ApiError && error.statusCode === 401) {
        wx.reLaunch({ url: '/pages/bind/index' })
      } else if (!quiet) {
        throw error
      }
    } finally {
      this.refreshingPrompts = false
    }
  },

  async refreshApprovals() {
    if (this.refreshingApprovals) return
    if (!this.deviceId) {
      if (this.data.approvals.length) this.setData({ approvals: [] })
      return
    }
    this.refreshingApprovals = true
    try {
      const approvals = await approvalService.list(this.deviceId)
      const views = approvals.map((approval) =>
        approvalView(approval, this.resolvingApprovalIds.includes(approval.id)))
      if (!sameData(this.data.approvals, views)) this.setData({ approvals: views })
    } catch (error) {
      if (error instanceof ApiError && error.statusCode === 401) {
        wx.reLaunch({ url: '/pages/bind/index' })
      }
    } finally {
      this.refreshingApprovals = false
    }
  },

  startInterventionPolling() {
    this.stopInterventionPolling()
    if (!this.conversationId || this.pageDisposed || !this.isCurrentPage()) return
    if (!this.data.loading) void this.reconcile()
    this.interventionTimer = setInterval(() => {
      if (this.pageDisposed || !this.isCurrentPage()) {
        this.stopInterventionPolling()
        return
      }
      void this.reconcile()
    }, LOCAL_RECONCILE_INTERVAL_MS)
  },

  stopInterventionPolling() {
    if (this.interventionTimer) clearInterval(this.interventionTimer)
    this.interventionTimer = undefined
  },

  isCurrentPage(): boolean {
    const pages = getCurrentPages()
    return pages.length > 0 && pages[pages.length - 1] === this
  },

  async openTaskDetail(event: DatasetEvent) {
    const messageId = String(event.currentTarget.dataset.messageId ?? '')
    const taskId = String(event.currentTarget.dataset.taskId ?? '')
    if (!messageId || this.data.loadingTaskMessageId) return
    this.setData({
      loadingTaskMessageId: messageId,
      actionError: '',
      taskPanelVisible: true,
      taskPanelTitle: '任务详情',
      taskPanelTasks: [],
      taskPanelLoading: true,
      taskPanelError: '',
    })
    try {
      const response = await conversationService.tasks(
        this.deviceId,
        this.conversationId,
        messageId,
        taskId || undefined,
      )
      if (!response.items.length) {
        this.setData({ taskPanelError: '这条消息没有任务详情' })
        return
      }
      this.setData({
        taskPanelTitle: response.items.length > 1 ? `任务详情（${response.items.length}）` : '任务详情',
        taskPanelTasks: response.items.map(taskView),
      })
    } catch (error) {
      this.setData({ taskPanelError: error instanceof Error ? error.message : '读取任务详情失败' })
    } finally {
      this.setData({ loadingTaskMessageId: '', taskPanelLoading: false })
    }
  },

  requestRevision(event: DatasetEvent) {
    if (this.data.submitting) return
    const task = this.data.taskPanelTasks.find(item => item.id === event.currentTarget.dataset.taskId)
    if (!task?.can_request_revision) return
    this.revisionTarget = task.revision
    this.setData({ reviewTaskId: task.id, reviewTaskTitle: task.title, taskPanelVisible: false, handoffStatus: '',
      reviewVersion: task.revision?.expected_requirement_version || '', canDispatch: task.revision?.can_dispatch === true,
      actionError: task.revision ? '' : '请升级电脑端与转发服务后再提交。', dispatchRevision: false })
  },

  toggleRevisionMode() {
    if (this.data.canDispatch && !this.data.submitting)
      this.setData({ dispatchRevision: !this.data.dispatchRevision })
  },

  changeKey() {
    return this.pendingKey + '.changes.v2'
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
        wx.getStorageSync<PendingChange>(this.changeKey())?.operation !== pending.operation) throw Error('回执不匹配')
    const same = this.data.reviewTaskId === pending.target && pending.digest === this.intentDigest(this.data.input.trim())
    this.setData({ hasChangeReceipt: true, handoffStatus: '要求第 ' + receipt.requirement_version + ' 版 · ' + stages[receipt.state],
      ...(same ? { input: '', canSend: false, reviewTaskId: '', reviewTaskTitle: '', actionError: '' } : {}) })
  },

  async checkChangeReceipt() {
    if (this.data.submitting || !this.changeScopeMatches()) return
    const pending = wx.getStorageSync<PendingChange>(this.changeKey())
    if (!pending) return
    this.setData({ hasChangeReceipt: true })
    try {
      const result = await conversationService.changeReceipt(this.deviceId, this.conversationId, pending.target,
        pending.operation, pending.source)
      if (!this.data.submitting) this.acceptChange(pending, result)
    } catch {
      if (this.changeScopeMatches() && !this.data.submitting)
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
      const old = wx.getStorageSync<PendingChange>(this.changeKey())
      const same = old && old.digest === digest && old.target === target && old.source === source &&
        old.mode === mode && JSON.stringify(old.versions) === JSON.stringify(versions)
      const operation = same ? old.operation : createAgentClientMessageId()
      const pending = { target, operation, source, versions, digest, mode }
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
    if (!this.data.submitting) this.setData({ reviewTaskId: '', reviewTaskTitle: '' })
  },

  intentDigest(input: string) {
    return deviceIdentityStore.bodyDigest(JSON.stringify([this.data.reviewTaskId, input]))
  },

  closeTaskPanel() {
    this.setData({ taskPanelVisible: false, taskPanelError: '' })
  },

  stopEvent() {},

  resolveApproval(event: DatasetEvent) {
    const approvalId = String(event.currentTarget.dataset.approvalId ?? '')
    const decision = String(event.currentTarget.dataset.decision ?? '') as 'accept' | 'acceptForSession' | 'decline'
    if (!approvalId || this.resolvingApprovalIds.includes(approvalId)) return
    const copy = decision === 'decline'
      ? { title: '拒绝这次操作？', content: '电脑上的当前任务会收到拒绝结果。', confirmText: '拒绝', confirmColor: '#FF3B30' }
      : decision === 'acceptForSession'
        ? { title: '允许当前会话？', content: '同一执行会话中的同类操作可能不再逐次询问。', confirmText: '允许会话', confirmColor: '#007AFF' }
        : { title: '批准这次操作？', content: '只批准当前显示的这一项本机操作。', confirmText: '批准', confirmColor: '#007AFF' }
    wx.showModal({
      ...copy,
      success: (result) => {
        if (result.confirm) void this.performResolveApproval(approvalId, decision)
      },
    })
  },

  async performResolveApproval(
    approvalId: string,
    decision: 'accept' | 'acceptForSession' | 'decline',
  ) {
    if (!this.deviceId) return
    this.resolvingApprovalIds.push(approvalId)
    await this.refreshApprovals()
    try {
      await approvalService.resolve(this.deviceId, approvalId, decision)
      await this.refreshApprovals()
      this.schedulePostSendReconciliation()
    } catch (error) {
      this.setData({ actionError: error instanceof Error ? error.message : '处理审批失败' })
    } finally {
      this.resolvingApprovalIds = this.resolvingApprovalIds.filter((id) => id !== approvalId)
      await this.refreshApprovals()
    }
  },

  rebuildPromptViews() {
    const prompts = this.promptRecords.map((record) => promptView(
      record,
      this.promptValues[record.id],
      this.promptSelections[record.id],
      this.submittingPromptIds.includes(record.id),
    ))
    if (!sameData(this.data.prompts, prompts)) this.setData({ prompts })
  },

  onInput(event: InputEvent) {
    this.setData({ input: event.detail.value, canSend: Boolean(event.detail.value.trim()) })
  },

  async submitMessage() {
    const input = this.data.input.trim()
    if (!input || this.data.submitting || this.data.disconnected || this.data.loading || this.data.error) return
    if (this.data.reviewTaskId) return this.submitRevision(input)
    const content = input
    if (content.length > 20_000) {
      this.setData({ actionError: '单条消息最多 20,000 个字符' })
      return
    }
    const optimistic: MessageView = {
      id: `pending-${Date.now()}`,
      role: 'user',
      content,
      text: content,
      markdownNodes: parseMarkdown(content),
      isUser: true,
      isAssistant: false,
      pending: true,
      canInspectTask: false,
    }
    const activeTurnId = this.data.activeTurnId
    const digest = this.intentDigest(input)
    let intent = prepareHandoff(this.pendingHandoff, digest, activeTurnId, createAgentClientMessageId(), Date.now())
    this.setData({ submitting: true })
    if (needsRetarget(intent, activeTurnId) || (this.pendingHandoff && this.pendingHandoff !== intent)) {
      const decision = await wx.showModal({
        title: '上次指令尚未确认',
        content: activeTurnId ? '请先核对电脑记录。确定放弃上次重试，向当前任务追加这条指令？' :
          '请先核对电脑记录。确定放弃上次重试，把这条指令作为新任务发送？',
        confirmText: activeTurnId ? '追加指令' : '新建任务',
      }).catch(() => undefined)
      if (!decision?.confirm || activeTurnId !== this.data.activeTurnId || this.pageDisposed) {
        this.setData({ submitting: false })
        return
      }
      intent = prepareHandoff(undefined, digest, activeTurnId, createAgentClientMessageId(), Date.now())
    }
    try { wx.setStorageSync(this.pendingKey, intent) } catch {
      this.setData({ submitting: false, handoffStatus: '无法保存重试凭据，请清理小程序存储后再试。' })
      return
    }
    this.pendingHandoff = intent
    this.runtimeEpoch++
    this.setData({
      handoffStatus: '',
      input: '',
      canSend: false,
      submitting: true,
      actionError: '',
      messages: [...this.data.messages, optimistic],
    })
    this.scrollToBottom()
    try {
      if (intent.guidance) {
        const response = await conversationService.guidance(
          this.deviceId, this.conversationId, intent.turnId, content, intent.clientMessageId,
        )
        if (!response.accepted) throw new Error('电脑未接受追加指令')
        this.adoptOptimisticMessageId(optimistic.id, response.message_id)
      } else {
        const response = await conversationService.send(
          this.deviceId, this.conversationId, content, intent.turnId, intent.clientMessageId,
        )
        if (!response.accepted) throw new Error('电脑未接受消息')
        this.adoptOptimisticMessageId(optimistic.id, response.user_message_id)
        this.setData({ activeTurnId: response.turn_id ?? '' })
      }
      this.runtimeEpoch++
      this.clearPending(intent)
      this.setData({ reviewTaskId: '', reviewTaskTitle: '' })
      this.setData({ handoffStatus: intent.guidance ? '电脑已收到追加指令' : '电脑已收到消息', disconnected: false })
      if (this.deviceId) companionListCache.invalidateResources(this.deviceId)
      this.schedulePostSendReconciliation()
    } catch (error) {
      this.setData({
        ...(this.data.input ? {} : { input, canSend: true }),
        messages: this.data.messages.filter((message) => message.id !== optimistic.id),
        handoffStatus: error instanceof ApiError && error.statusCode === 409
          ? '任务状态已变，未自动创建新任务。请核对记录后再发送。'
          : '发送尚未确认。恢复连接后会核对电脑记录，请勿重复提交。',
        actionError: error instanceof Error ? error.message : '消息发送失败',
      })
    } finally {
      this.setData({ submitting: false })
      if (this.pendingHandoff && !this.pageDisposed) {
        this.checkReceipt(this.data.messages.filter(m => !m.pending))
        if (this.pendingHandoff) this.retryConnection()
      }
    }
  },

  async stopTurn() {
    if (!this.data.activeTurnId || this.data.stopping) return
    this.setData({ stopping: true, actionError: '' })
    try {
      await conversationService.stop(this.deviceId, this.conversationId, this.data.activeTurnId)
      this.runtimeEpoch++
      this.setData({ activeTurnId: '' })
      this.schedulePostSendReconciliation()
    } catch (error) {
      this.setData({ actionError: error instanceof Error ? error.message : '停止失败' })
    } finally {
      this.setData({ stopping: false })
    }
  },

  onPromptInput(event: InputEvent) {
    const promptId = String(event.currentTarget.dataset.promptId ?? '')
    const fieldKey = String(event.currentTarget.dataset.fieldKey ?? '')
    if (!promptId || !fieldKey) return
    this.promptValues[promptId] = {
      ...(this.promptValues[promptId] ?? {}),
      [fieldKey]: event.detail.value,
    }
    this.rebuildPromptViews()
  },

  toggleChoice(event: DatasetEvent) {
    const promptId = String(event.currentTarget.dataset.promptId ?? '')
    const value = String(event.currentTarget.dataset.value ?? '')
    const prompt = this.data.prompts.find((item) => item.id === promptId)
    if (!prompt?.choice || !value || this.submittingPromptIds.includes(promptId)) return
    const selected = new Set(this.promptSelections[promptId] ?? prompt.selection)
    if (prompt.choice.multiple) {
      if (selected.has(value)) selected.delete(value)
      else if (selected.size < prompt.choice.maximum) selected.add(value)
    } else {
      selected.clear()
      selected.add(value)
    }
    this.promptSelections[promptId] = Array.from(selected)
    this.rebuildPromptViews()
  },

  async submitPrompt(event: DatasetEvent) {
    const promptId = String(event.currentTarget.dataset.promptId ?? '')
    const prompt = this.data.prompts.find((item) => item.id === promptId)
    if (!prompt?.valid || this.submittingPromptIds.includes(promptId)) return
    this.submittingPromptIds.push(promptId)
    this.rebuildPromptViews()
    try {
      const selection = prompt.choice
        ? prompt.choice.multiple ? prompt.selection : prompt.selection[0]
        : undefined
      await askUserService.submit(
        promptId,
        this.deviceId,
        this.conversationId,
        prompt.values,
        selection,
      )
      delete this.promptValues[promptId]
      delete this.promptSelections[promptId]
      await this.refreshPrompts()
    } catch (error) {
      this.setData({ actionError: error instanceof Error ? error.message : '提交答复失败' })
    } finally {
      this.submittingPromptIds = this.submittingPromptIds.filter((id) => id !== promptId)
      this.rebuildPromptViews()
    }
  },

  cancelPrompt(event: DatasetEvent) {
    const promptId = String(event.currentTarget.dataset.promptId ?? '')
    if (!promptId || this.submittingPromptIds.includes(promptId)) return
    wx.showModal({
      title: '取消这个请求？',
      content: '电脑上的当前任务会收到取消结果。',
      confirmText: '取消请求',
      confirmColor: '#FF3B30',
      success: (result) => {
        if (result.confirm) void this.performCancelPrompt(promptId)
      },
    })
  },

  async performCancelPrompt(promptId: string) {
    this.submittingPromptIds.push(promptId)
    this.rebuildPromptViews()
    try {
      await askUserService.cancel(promptId, this.deviceId, this.conversationId)
      await this.refreshPrompts()
    } catch (error) {
      this.setData({ actionError: error instanceof Error ? error.message : '取消请求失败' })
    } finally {
      this.submittingPromptIds = this.submittingPromptIds.filter((id) => id !== promptId)
      this.rebuildPromptViews()
    }
  },

  scheduleReconcile() {
    if (this.reconcileTimer) clearTimeout(this.reconcileTimer)
    this.reconcileTimer = setTimeout(() => void this.reconcile(), 350)
  },

  adoptOptimisticMessageId(temporaryId: string, authoritativeId?: string) {
    // History can arrive while POST is in flight. Keep its sequence, content
    // and revision instead of replacing it with a second, optimistic copy.
    const messages = this.data.messages
    if (authoritativeId && messages.some(m => m.id === authoritativeId && !m.pending)) {
      this.setData({ messages: messages.filter(m => m.id !== temporaryId) })
      return
    }
    this.setData({
      messages: messages.map(message => message.id === temporaryId
        ? { ...message, id: authoritativeId || temporaryId, pending: false }
        : message),
    })
  },

  schedulePostSendReconciliation() {
    this.postSendTimers.forEach((timer) => clearTimeout(timer))
    this.postSendTimers = [500, 1_500, 4_000].map((delay) =>
      setTimeout(() => void this.reconcile(), delay),
    )
  },

  scrollToBottom() {
    this.setData({ scrollTarget: '' }, () => {
      wx.nextTick(() => this.setData({ scrollTarget: 'timeline-bottom' }))
    })
  },
})
