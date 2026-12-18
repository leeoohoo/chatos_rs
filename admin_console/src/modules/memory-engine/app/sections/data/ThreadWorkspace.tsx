// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

import { Card, Empty, Space, Table, Tabs, Tag, Typography } from 'antd';
import type { TableColumnsType, TabsProps } from 'antd';

import type { EngineSubjectMemory, EngineThread } from '../../../types';
import {
  formatStructuredText,
  statusColor,
  threadDisplayName,
  threadScopeKey,
  toLocal,
} from '../../utils';
import { ThreadReadingPane } from './ThreadReadingPane';
import type { DataDetailTab, ThreadWorkspaceProps, UserLabelMap } from './types';

const { Paragraph, Text } = Typography;

function shortText(value?: string | null): string {
  const trimmed = value?.trim();
  return trimmed ? trimmed : '-';
}

function statusTag(value?: string | null) {
  const text = shortText(value);
  return <Tag color={statusColor(text)}>{text}</Tag>;
}

function tenantDisplayText(tenantId: string, tenantLabelsById: UserLabelMap): string {
  const user = tenantLabelsById[tenantId];
  if (!user) {
    return tenantId;
  }
  const username = user.username.trim();
  const displayName = user.display_name.trim();
  const label = displayName || username || tenantId;
  return username && username !== label ? `${label} (${username})` : label;
}

function jsonBlock(value: unknown) {
  const text = formatStructuredText(value);
  if (!text) {
    return <Text type="secondary">无</Text>;
  }
  return <pre className="engine-record-modal-pre">{text}</pre>;
}

function threadColumns(
  selectedThread: EngineThread | null,
  tenantLabelsById: UserLabelMap,
): TableColumnsType<EngineThread> {
  const selectedKey = threadScopeKey(selectedThread);
  return [
    {
      title: '线程',
      key: 'thread',
      width: 270,
      render: (_value, record) => (
        <div className="engine-thread-cell">
          <Text strong className="engine-thread-title" ellipsis>
            {threadDisplayName(record)}
          </Text>
          <Text className="engine-thread-id" type="secondary" copyable>
            {record.id}
          </Text>
        </div>
      ),
    },
    {
      title: '租户 / 来源',
      key: 'scope',
      width: 220,
      render: (_value, record) => (
        <Space direction="vertical" size={2}>
          <Text>{tenantDisplayText(record.tenant_id, tenantLabelsById)}</Text>
          <Text type="secondary">{record.source_id}</Text>
        </Space>
      ),
    },
    {
      title: '状态',
      key: 'status',
      width: 120,
      render: (_value, record) => (
        <Space direction="vertical" size={2}>
          {statusTag(record.status)}
          <Tag>{record.summary_status}</Tag>
        </Space>
      ),
    },
    {
      title: '待处理',
      key: 'pending',
      width: 100,
      align: 'right',
      render: (_value, record) => record.pending_record_count,
    },
    {
      title: '更新',
      dataIndex: 'updated_at',
      key: 'updated_at',
      width: 180,
      render: toLocal,
    },
    {
      title: '',
      key: 'selected',
      width: 1,
      render: (_value, record) =>
        threadScopeKey(record) === selectedKey ? <span aria-label="selected" /> : null,
    },
  ];
}

const memoryColumns: TableColumnsType<EngineSubjectMemory> = [
  {
    title: '记忆键',
    dataIndex: 'memory_key',
    key: 'memory_key',
    width: 180,
    render: (value?: string | null) => <Text copyable>{shortText(value)}</Text>,
  },
  {
    title: '类型',
    dataIndex: 'memory_type',
    key: 'memory_type',
    width: 120,
  },
  {
    title: '层级',
    dataIndex: 'level',
    key: 'level',
    width: 80,
    align: 'right',
  },
  {
    title: '内容',
    dataIndex: 'text',
    key: 'text',
    render: (value?: string | null) => (
      <Paragraph ellipsis={{ rows: 3 }} style={{ marginBottom: 0 }}>
        {shortText(value)}
      </Paragraph>
    ),
  },
  {
    title: '状态',
    dataIndex: 'status',
    key: 'status',
    width: 110,
    render: statusTag,
  },
  {
    title: '更新',
    dataIndex: 'updated_at',
    key: 'updated_at',
    width: 180,
    render: toLocal,
  },
];

function memoriesTable(props: ThreadWorkspaceProps) {
  return (
    <div className="engine-data-tab-pane">
      <Table<EngineSubjectMemory>
        className="engine-fill-table"
        rowKey="id"
        dataSource={props.subjectMemories}
        loading={props.threadDetailLoading}
        columns={memoryColumns}
        pagination={{ pageSize: 10 }}
        scroll={{ x: 980, y: 'calc(100vh - 430px)' }}
        expandable={{
          columnTitle: '详情',
          columnWidth: 64,
          expandRowByClick: true,
          expandedRowRender: (memory) => jsonBlock(memory),
        }}
      />
    </div>
  );
}

function detailItems(props: ThreadWorkspaceProps): TabsProps['items'] {
  return [
    {
      key: 'records',
      label: props.threadRecordTotal > 0 ? `会话记录（${props.threadRecordTotal}）` : '会话记录',
      children: <ThreadReadingPane props={props} />,
    },
    {
      key: 'summaries',
      label: '会话总结',
      children: <ThreadReadingPane props={props} summaries />,
    },
    ...(props.showMemories === false ? [] : [{
      key: 'memories',
      label: `主题记忆 (${props.subjectMemories.length})`,
      children: memoriesTable(props),
    }]),
  ];
}

export function ThreadWorkspace(props: ThreadWorkspaceProps) {
  const {
    threads,
    threadsLoading,
    selectedThread,
    onSelectThread,
    detailTab,
    onDetailTabChange,
  } = props;
  const threadTotal =
    (props.threadPage - 1) * props.threadPageSize +
    threads.length +
    (props.threadHasMore ? 1 : 0);

  return (
    <div className="engine-data-workspace">
      <div className="engine-data-column">
        <Card className="engine-data-card" title={`线程（第 ${props.threadPage} 页）`}>
          <div className="engine-data-table-shell">
            <Table<EngineThread>
              className="engine-fill-table"
              rowKey={(record) => threadScopeKey(record) ?? record.id}
              dataSource={threads}
              loading={threadsLoading}
              columns={threadColumns(selectedThread, props.tenantLabelsById ?? {})}
              pagination={{
                current: props.threadPage,
                pageSize: props.threadPageSize,
                total: threadTotal,
                showSizeChanger: true,
                pageSizeOptions: [20, 50, 100, 200, 500],
                onChange: props.onThreadPageChange,
                showLessItems: true,
                itemRender: (pageNumber, type, originalElement) => {
                  if (type === 'page' && pageNumber > props.threadMaxReachablePage) {
                    return <span aria-disabled="true">{pageNumber}</span>;
                  }
                  if (type === 'jump-prev' || type === 'jump-next') {
                    return <span aria-disabled="true">•••</span>;
                  }
                  return originalElement;
                },
              }}
              scroll={{ x: 880, y: 'calc(100vh - 390px)' }}
              rowClassName={(record) =>
                threadScopeKey(record) === threadScopeKey(selectedThread)
                  ? 'engine-thread-row engine-thread-row--selected'
                  : 'engine-thread-row'
              }
              onRow={(record) => ({
                onClick: () => onSelectThread(record),
              })}
            />
          </div>
        </Card>
      </div>
      <div className="engine-data-column">
        {selectedThread ? (
          <Card
            className="engine-data-card"
            title={threadDisplayName(selectedThread)}
            extra={<Text type="secondary">{selectedThread.id}</Text>}
          >
            <Tabs
              className="engine-data-detail-tabs"
              activeKey={detailTab}
              onChange={(key) => onDetailTabChange(key as DataDetailTab)}
              items={detailItems(props)}
            />
          </Card>
        ) : (
          <Card className="engine-data-card engine-data-card--empty">
            <div className="engine-data-empty">
              <Empty description="选择一个线程查看详情" />
            </div>
          </Card>
        )}
      </div>
    </div>
  );
}

export function ThreadDetailWorkspace(props: ThreadWorkspaceProps & {
  title?: string;
  conversationId?: string;
  conversationKind?: string;
  latestRecordAt?: string;
  emptyText?: string;
}) {
  if (!props.selectedThread) {
    return (
      <Card className="engine-data-card engine-data-card--empty">
        <div className="engine-data-empty">
          <Empty description={props.emptyText ?? '选择一个会话查看详情'} />
        </div>
      </Card>
    );
  }

  return (
    <Card
      className="engine-data-card engine-thread-detail-card"
      title={(
        <div className="engine-thread-detail-heading">
          <h3>{props.title ?? threadDisplayName(props.selectedThread)}</h3>
          {(props.conversationKind || props.latestRecordAt) && (
            <div className="engine-thread-heading-meta">
              {props.conversationKind && <span>{props.conversationKind}</span>}
              {props.latestRecordAt && (
                <span>最近一条记录 <time dateTime={props.latestRecordAt}>{toLocal(props.latestRecordAt)}</time></span>
              )}
            </div>
          )}
        </div>
      )}
      extra={(
        <details className="engine-thread-reference">
          <summary>会话编号</summary>
          <Text copyable>{props.conversationId ?? props.selectedThread.id}</Text>
        </details>
      )}
    >
      <Tabs
        className="engine-data-detail-tabs"
        activeKey={props.detailTab}
        onChange={(key) => props.onDetailTabChange(key as DataDetailTab)}
        items={detailItems(props)}
      />
    </Card>
  );
}
