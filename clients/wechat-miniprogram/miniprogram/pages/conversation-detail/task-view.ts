import type { CompanionTask } from '../../models/api'
import { parseMarkdown } from '../../components/markdown-view/index'

type MarkdownNode = ReturnType<typeof parseMarkdown>[number]

type TaskProcessView = {
  id: string
  title: string
  detail: string
  detailNodes: MarkdownNode[]
  occurredAt: string
  status: string
  statusLabel: string
}

export type TaskView = CompanionTask & {
  statusLabel: string
  resultText: string
  reportText: string
  objectiveNodes: MarkdownNode[]
  descriptionNodes: MarkdownNode[]
  resultNodes: MarkdownNode[]
  reportNodes: MarkdownNode[]
  timeline: TaskProcessView[]
}

function taskStatusLabel(status?: string): string {
  switch (status?.toLowerCase()) {
    case 'queued': return '排队中'
    case 'running': return '执行中'
    case 'succeeded':
    case 'completed': return '已完成'
    case 'failed': return '失败'
    case 'cancelled':
    case 'canceled': return '已取消'
    case 'blocked': return '等待处理'
    default: return status || '状态未知'
  }
}

function reportText(report: unknown): string {
  if (typeof report === 'string') return report
  if (!report || typeof report !== 'object' || Array.isArray(report)) return ''
  const value = report as Record<string, unknown>
  for (const key of ['content', 'summary', 'output', 'text']) {
    if (typeof value[key] === 'string') return value[key] as string
  }
  return ''
}

function taskTimeline(task: CompanionTask): TaskProcessView[] {
  const log = task.process_log?.trim()
  if (!log) return []
  const entries: Array<{ title: string; detail: string; occurredAt: string }> = []
  let current: { title: string; detail: string; occurredAt: string } | undefined
  const append = () => {
    if (!current) return
    current.detail = current.detail.trim() || '暂无过程说明'
    entries.push(current)
    current = undefined
  }
  log.replace(/\r\n?/g, '\n').split('\n').forEach((line) => {
    const header = line.match(/^\[([^\]]+)]\s*(.*)$/)
    if (header) {
      append()
      current = { occurredAt: header[1].trim(), title: header[2].trim() || '过程记录', detail: '' }
    } else if (line.trim() || current) {
      if (!current) current = { occurredAt: '', title: '过程记录', detail: line }
      else current.detail += current.detail ? `\n${line}` : line
    }
  })
  append()
  return entries.map((entry, index) => {
    const status = index === entries.length - 1 ? (task.status || 'succeeded') : 'succeeded'
    return {
      id: `${task.id}-process-${index}`,
      ...entry,
      detailNodes: parseMarkdown(entry.detail),
      status,
      statusLabel: taskStatusLabel(status),
    }
  })
}

export function taskView(task: CompanionTask): TaskView {
  const result = task.result_summary || task.last_run?.result_summary || task.last_run?.error_message || ''
  const report = reportText(task.last_run?.report)
  return {
    ...task,
    statusLabel: taskStatusLabel(task.status),
    resultText: result,
    reportText: report,
    objectiveNodes: parseMarkdown(task.objective || ''),
    descriptionNodes: parseMarkdown(task.description || ''),
    resultNodes: parseMarkdown(result),
    reportNodes: parseMarkdown(report),
    timeline: taskTimeline(task),
  }
}
