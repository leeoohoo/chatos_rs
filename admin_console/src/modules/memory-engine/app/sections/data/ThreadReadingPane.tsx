// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

import {
  DownOutlined,
  FileTextOutlined,
  MessageOutlined,
  RobotOutlined,
  SettingOutlined,
  ToolOutlined,
  UserOutlined,
} from '@ant-design/icons';
import { Empty, Pagination, Spin } from 'antd';
import { useState, type ReactNode } from 'react';

import type { EngineRecord, EngineSummary } from '../../../types';
import { formatStructuredText, isJsonLikeText, statusColor, toLocal } from '../../utils';
import { memoryFactSections } from './MemoryDetail';
import type { ThreadWorkspaceProps } from './types';

type ReadingPaneData = Pick<ThreadWorkspaceProps,
  | 'threadRecords' | 'threadRecordsLoading' | 'threadRecordPage' | 'threadRecordPageSize'
  | 'threadRecordTotal' | 'threadRecordMaxReachablePage' | 'onThreadRecordPageChange'
  | 'threadSummaries' | 'threadDetailLoading' | 'threadSummaryPage' | 'threadSummaryPageSize'
  | 'threadSummaryHasMore' | 'threadSummaryMaxReachablePage' | 'onThreadSummaryPageChange'
>;

const recordRoles = {
  user: { title: '用户', icon: UserOutlined, tone: 'user' },
  assistant: { title: 'Agent', icon: RobotOutlined, tone: 'agent' },
  tool: { title: '工具执行', icon: ToolOutlined, tone: 'neutral' },
  system: { title: '系统记录', icon: SettingOutlined, tone: 'neutral' },
} as const;

function TechnicalData({ value }: { value: EngineSummary | EngineRecord }) {
  const [open, setOpen] = useState(false);
  return (
    <details className="engine-thread-technical" onToggle={(event) => setOpen(event.currentTarget.open)}>
      <summary>技术详情（原始数据）</summary>
      {open && <pre className="engine-record-modal-pre">{formatStructuredText(value)}</pre>}
    </details>
  );
}

function ReadingEntry({
  icon,
  tone,
  title,
  date,
  metadata,
  preview,
  children,
}: {
  icon: ReactNode;
  tone: 'user' | 'agent' | 'summary' | 'neutral';
  title: string;
  date: string;
  metadata?: ReactNode;
  preview: ReactNode;
  children: ReactNode;
}) {
  return (
    <li className="engine-thread-reading-item">
      <details className="engine-thread-reading-entry" data-tone={tone}>
        <summary>
          <span className="engine-thread-entry-icon" aria-hidden="true">{icon}</span>
          <span className="engine-thread-entry-heading">
            <strong>{title}</strong>
            <span className="engine-thread-entry-meta">
              <time dateTime={date}>{toLocal(date)}</time>
              {metadata}
            </span>
          </span>
          <span className="engine-thread-entry-action">
            <span className="engine-thread-entry-open-label">查看详情</span>
            <span className="engine-thread-entry-close-label">收起详情</span>
            <DownOutlined aria-hidden="true" />
          </span>
          <span className="engine-thread-entry-preview">{preview}</span>
        </summary>
        <div className="engine-thread-entry-body">{children}</div>
      </details>
    </li>
  );
}

function SummaryEntry({ summary }: { summary: EngineSummary }) {
  const rawGoal = summary.structured_payload?.current_goal;
  const goal = typeof rawGoal === 'string' ? rawGoal.trim() : '';
  const sections = memoryFactSections(summary);
  const plainText = summary.summary_text?.trim();
  const noMemory = summary.summary_type === 'thread_noop';
  const title = noMemory ? '无新增记忆' : summary.level > 0 ? '会话汇总' : '会话片段总结';
  const structured = Boolean(goal || sections.length);
  const body = noMemory
    ? '这段记录没有提取出需要长期保留的记忆。'
    : plainText || '这条总结没有可展示的内容。';
  const status = summary.status === 'failed' ? '生成失败'
    : summary.status === 'running' ? '生成中'
      : summary.status === 'pending' ? '待生成' : null;

  return (
    <ReadingEntry
      icon={<FileTextOutlined />}
      tone="summary"
      title={title}
      date={summary.created_at}
      metadata={<>
        {summary.source_record_count > 0 && (
          <span>{summary.source_record_count} {summary.level > 0 ? '段来源总结' : '条来源记录'}</span>
        )}
        {status && <span data-status={statusColor(summary.status)}>{status}</span>}
      </>}
      preview={goal || sections[0]?.facts[0]?.value || body}
    >
      {goal && (
        <section className="engine-thread-summary-goal">
          <h4>当时的目标</h4>
          <p>{goal}</p>
        </section>
      )}
      {sections.map((section) => (
        <section className="engine-thread-summary-section" key={section.key}>
          <h4>{section.label}</h4>
          <ul>{section.facts.map((fact, index) => <li key={`${fact.key}-${index}`}>{fact.value}</li>)}</ul>
        </section>
      ))}
      {!structured && <p>{body}</p>}
      <TechnicalData value={summary} />
    </ReadingEntry>
  );
}

function RecordEntry({ record }: { record: EngineRecord }) {
  const role = Object.hasOwn(recordRoles, record.role)
    ? recordRoles[record.role as keyof typeof recordRoles]
    : { title: '会话记录', icon: MessageOutlined, tone: 'neutral' as const };
  const Icon = role.icon;
  const isTool = role === recordRoles.tool;
  const toolName = record.metadata?.toolName ?? record.metadata?.tool_name;
  const content = record.content?.trim();
  const visibleContent = isTool && content && isJsonLikeText(content) ? undefined : content;
  const emptyText = record.metadata?.toolCalls || record.metadata?.tool_calls
    ? 'Agent 发起了工具调用。'
    : '这条记录没有可展示的文字。';
  const preview = isTool
    ? (typeof toolName === 'string' && toolName.trim()) || '查看工具返回的内容'
    : content || emptyText;

  return (
    <ReadingEntry icon={<Icon />} tone={role.tone} title={role.title} date={record.created_at} preview={preview}>
      <p>{visibleContent || (isTool ? '工具返回的数据可以在技术详情中查看。' : emptyText)}</p>
      <TechnicalData value={record} />
    </ReadingEntry>
  );
}

export function ThreadReadingPane({
  props,
  summaries = false,
}: {
  props: ReadingPaneData;
  summaries?: boolean;
}) {
  const items = summaries ? props.threadSummaries : props.threadRecords;
  const page = summaries ? props.threadSummaryPage : props.threadRecordPage;
  const pageSize = summaries ? props.threadSummaryPageSize : props.threadRecordPageSize;
  const maxReachablePage = summaries ? props.threadSummaryMaxReachablePage : props.threadRecordMaxReachablePage;
  const loading = summaries ? props.threadDetailLoading : props.threadRecordsLoading;
  const total = summaries
    ? (page - 1) * pageSize + items.length + Number(props.threadSummaryHasMore)
    : props.threadRecordTotal;
  const entries = summaries
    ? props.threadSummaries.map((summary) => <SummaryEntry key={summary.id} summary={summary} />)
    : props.threadRecords.map((record) => <RecordEntry key={record.id} record={record} />);

  return (
    <div className="engine-thread-reading" aria-busy={loading}>
      <div className="engine-thread-reading-scroll" key={`page-${page}-${pageSize}`}>
        <Spin spinning={loading}>
          {entries.length > 0 ? (
            <ol className="engine-thread-reading-list" aria-label={summaries ? '会话总结' : '会话记录'}>
              {entries}
            </ol>
          ) : !loading && (
            <Empty
              image={Empty.PRESENTED_IMAGE_SIMPLE}
              description={summaries ? '这段会话还没有总结' : '这段会话还没有记录'}
            />
          )}
        </Spin>
      </div>
      {total > 0 && (
        <footer className="engine-thread-reading-footer">
          <Pagination
            size="small"
            current={page}
            pageSize={pageSize}
            total={total}
            disabled={loading}
            showLessItems
            showSizeChanger
            pageSizeOptions={[10, 20, 50, 100]}
            onChange={summaries ? props.onThreadSummaryPageChange : props.onThreadRecordPageChange}
            itemRender={(pageNumber, type, originalElement) => {
              if (type === 'page' && pageNumber > maxReachablePage) {
                return <span aria-disabled="true">{pageNumber}</span>;
              }
              if (type === 'jump-prev' || type === 'jump-next') {
                return <span aria-disabled="true">•••</span>;
              }
              return originalElement;
            }}
          />
        </footer>
      )}
    </div>
  );
}
