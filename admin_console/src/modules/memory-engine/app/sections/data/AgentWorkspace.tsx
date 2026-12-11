// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

import { ArrowLeftOutlined } from '@ant-design/icons';
import { Button, Card, Descriptions, Drawer, Space, Table, Tabs, Tag, Typography } from 'antd';
import type { TableColumnsType, TabsProps } from 'antd';
import { useEffect, useState } from 'react';

import type {
  EngineAgentConversation,
  EngineAgentDirectoryItem,
  EngineAgentProject,
  EngineSubjectMemory,
} from '../../../types';
import { statusColor, toLocal } from '../../utils';
import { MemoryDetail } from './MemoryDetail';
import { ThreadDetailWorkspace } from './ThreadWorkspace';
import type { AgentWorkspaceProps, UserLabelMap } from './types';

const { Paragraph, Text } = Typography;

function displayName(value: string, explicit?: string | null): string {
  return explicit?.trim() || value;
}

function tenantDisplayText(tenantId: string, tenantLabelsById: UserLabelMap): string {
  const user = tenantLabelsById[tenantId];
  if (!user) return tenantId;
  const username = user.username.trim();
  const name = user.display_name.trim() || username || tenantId;
  return username && username !== name ? `${name} (${username})` : name;
}

function memoryColumns(): TableColumnsType<EngineSubjectMemory> {
  return [
    {
      title: '类型',
      dataIndex: 'memory_type',
      key: 'memory_type',
      width: 140,
      render: (value: string) => <Tag>{value}</Tag>,
    },
    {
      title: '层级',
      dataIndex: 'level',
      key: 'level',
      width: 70,
      align: 'right',
    },
    {
      title: '记忆内容',
      dataIndex: 'text',
      key: 'text',
      render: (value?: string | null) => (
        <Paragraph ellipsis={{ rows: 4 }} style={{ marginBottom: 0 }}>
          {value?.trim() || '-'}
        </Paragraph>
      ),
    },
    {
      title: '状态',
      dataIndex: 'status',
      key: 'status',
      width: 100,
      render: (value: string) => <Tag color={statusColor(value)}>{value}</Tag>,
    },
    {
      title: '更新',
      dataIndex: 'updated_at',
      key: 'updated_at',
      width: 180,
      render: toLocal,
    },
  ];
}

function MemoryTable(props: {
  items: EngineSubjectMemory[];
  loading: boolean;
  emptyText: string;
  page: number;
  pageSize: number;
  hasMore: boolean;
  onPageChange: (page: number, pageSize: number) => void;
  scrollY?: number | string;
}) {
  const total = (props.page - 1) * props.pageSize +
    props.items.length + (props.hasMore ? 1 : 0);
  return (
    <Table<EngineSubjectMemory>
      className="engine-fill-table"
      rowKey="id"
      dataSource={props.items}
      loading={props.loading}
      columns={memoryColumns()}
      pagination={{
        current: props.page,
        pageSize: props.pageSize,
        total,
        showSizeChanger: true,
        pageSizeOptions: [10, 20, 50, 100],
        onChange: props.onPageChange,
        showLessItems: true,
      }}
      scroll={{ x: 900, y: props.scrollY ?? 'calc(100vh - 470px)' }}
      locale={{ emptyText: props.emptyText }}
      expandable={{
        columnTitle: '详情',
        columnWidth: 64,
        expandRowByClick: true,
        expandedRowRender: (memory) => <MemoryDetail memory={memory} />,
      }}
    />
  );
}

function agentColumns(
  labels: UserLabelMap,
  onDetails: (agent: EngineAgentDirectoryItem) => void,
): TableColumnsType<EngineAgentDirectoryItem> {
  return [
    {
      title: 'Agent',
      key: 'agent',
      render: (_value, agent) => (
        <div className="engine-thread-cell">
          <Text strong>{displayName(agent.agent_id, agent.display_name)}</Text>
          <Text type="secondary" copyable>{agent.agent_id}</Text>
        </div>
      ),
    },
    {
      title: '用户 / 来源',
      key: 'scope',
      width: 210,
      render: (_value, agent) => (
        <Space direction="vertical" size={2}>
          <Text>{tenantDisplayText(agent.tenant_id, labels)}</Text>
          <Text type="secondary">{agent.source_id}</Text>
        </Space>
      ),
    },
    {
      title: '更新',
      dataIndex: 'updated_at',
      key: 'updated_at',
      width: 180,
      render: toLocal,
    },
    {
      title: '操作',
      key: 'actions',
      width: 90,
      render: (_value, agent) => (
        <Button type="link" onClick={() => onDetails(agent)}>详情</Button>
      ),
    },
  ];
}

function projectColumns(
  onDetails: (project: EngineAgentProject) => void,
): TableColumnsType<EngineAgentProject> {
  return [
    {
      title: '项目',
      key: 'project',
      render: (_value, project) => (
        <div className="engine-thread-cell">
          <Text strong>{displayName(project.project_id, project.display_name)}</Text>
          <Text type="secondary" copyable>{project.project_id}</Text>
        </div>
      ),
    },
    {
      title: '更新',
      dataIndex: 'updated_at',
      key: 'updated_at',
      width: 180,
      render: toLocal,
    },
    {
      title: '操作',
      key: 'actions',
      width: 90,
      render: (_value, project) => (
        <Button type="link" onClick={() => onDetails(project)}>详情</Button>
      ),
    },
  ];
}

function conversationProjectName(conversation: EngineAgentConversation): string {
  if (!conversation.project_subject_id) return '无项目';
  return displayName(
    conversation.project_subject_id.replace(/^project:/, ''),
    conversation.project_display_name,
  );
}

function conversationKindLabel(kind: string): string {
  switch (kind) {
    case 'agent_task':
      return 'Agent 任务';
    case 'todo_execution':
      return '待办执行';
    case 'main_chat':
      return '主会话';
    case 'agent_conversation':
      return 'Agent 对话';
    case 'approval_agent':
      return '审批会话';
    case 'agent_team_run':
      return 'Agent 团队任务';
    default:
      return kind;
  }
}

function conversationIdentity(conversation: EngineAgentConversation): string {
  if (conversation.thread_kind === 'agent_conversation') return conversation.thread_id;
  const conversationId = conversation.conversation_id?.trim();
  if (conversationId) return conversationId;
  if (conversation.thread_kind === 'main_chat' || conversation.thread_kind === 'agent_conversation') {
    return '历史记录（无会话 ID）';
  }
  return conversation.thread_id;
}

function conversationColumns(
  onDetails: (conversation: EngineAgentConversation) => void,
): TableColumnsType<EngineAgentConversation> {
  return [
    {
      title: 'Thread',
      key: 'conversation',
      render: (_value, conversation) => (
        <div className="engine-thread-cell">
          <Text copyable>
            {conversationIdentity(conversation)}
          </Text>
        </div>
      ),
    },
    {
      title: '归属项目',
      key: 'project',
      width: 260,
      render: (_value, conversation) => (
        <div className="engine-thread-cell">
          <Text strong>{conversationProjectName(conversation)}</Text>
          {conversation.project_subject_id ? (
            <Text type="secondary" copyable>
              {conversation.project_subject_id.replace(/^project:/, '')}
            </Text>
          ) : null}
        </div>
      ),
    },
    {
      title: '类型',
      dataIndex: 'thread_kind',
      key: 'thread_kind',
      width: 110,
      render: (value: string) => <Tag>{conversationKindLabel(value)}</Tag>,
    },
    {
      title: '记录',
      dataIndex: 'record_count',
      key: 'record_count',
      width: 80,
      align: 'right',
    },
    {
      title: '状态',
      key: 'status',
      width: 120,
      render: (_value, conversation) => (
        <Space direction="vertical" size={2}>
          <Tag color={statusColor(conversation.status)}>{conversation.status}</Tag>
          <Tag>{conversation.summary_status}</Tag>
        </Space>
      ),
    },
    {
      title: '更新',
      dataIndex: 'updated_at',
      key: 'updated_at',
      width: 180,
      render: toLocal,
    },
    {
      title: '操作',
      key: 'actions',
      width: 90,
      render: (_value, conversation) => (
        <Button type="link" onClick={() => onDetails(conversation)}>详情</Button>
      ),
    },
  ];
}

export function AgentWorkspace(props: AgentWorkspaceProps) {
  const [activeTab, setActiveTab] = useState('memories');

  useEffect(() => {
    setActiveTab('memories');
  }, [props.selectedAgent?.agent_subject_id, props.selectedAgent?.tenant_id, props.selectedAgent?.source_id]);

  const agent = props.selectedAgent;
  const agentTotal = (props.agentPage - 1) * props.agentPageSize +
    props.agents.length + (props.agentHasMore ? 1 : 0);
  const conversationTotal = (props.conversationPage - 1) * props.conversationPageSize +
    props.conversations.length + (props.conversationHasMore ? 1 : 0);

  if (!agent) {
    return (
      <div className="engine-agent-workspace">
        <Card className="engine-data-card" title="Agent 列表">
          <Table<EngineAgentDirectoryItem>
            className="engine-fill-table"
            rowKey={(item) => `${item.tenant_id}::${item.source_id}::${item.agent_subject_id}`}
            dataSource={props.agents}
            loading={props.agentsLoading}
            columns={agentColumns(props.tenantLabelsById ?? {}, props.onSelectAgent)}
            pagination={{
              current: props.agentPage,
              pageSize: props.agentPageSize,
              total: agentTotal,
              showSizeChanger: true,
              pageSizeOptions: [20, 50, 100],
              onChange: props.onAgentPageChange,
              showLessItems: true,
            }}
            scroll={{ x: 860, y: 'calc(100vh - 390px)' }}
            locale={{ emptyText: '没有符合条件的 Agent' }}
          />
        </Card>
      </div>
    );
  }

  const detailItems: TabsProps['items'] = [
        {
          key: 'memories',
          label: 'Agent 记忆',
          children: (
            <div className="engine-data-tab-pane">
              <MemoryTable
                items={props.agentMemories}
                loading={props.agentMemoriesLoading}
                emptyText="该 Agent 尚未形成长期记忆"
                page={props.agentMemoryPage}
                pageSize={props.agentMemoryPageSize}
                hasMore={props.agentMemoryHasMore}
                onPageChange={props.onAgentMemoryPageChange}
              />
            </div>
          ),
        },
        {
          key: 'projects',
          label: '项目',
          children: (
            <div className="engine-agent-project-pane">
              <Table<EngineAgentProject>
                className="engine-fill-table"
                rowKey="project_subject_id"
                dataSource={props.projects}
                loading={props.projectsLoading}
                columns={projectColumns(props.onSelectProject)}
                pagination={false}
                scroll={{ x: 700, y: 'calc(100vh - 390px)' }}
                locale={{ emptyText: '该 Agent 尚无项目记录' }}
              />
              <Drawer
                className="engine-project-memory-drawer"
                title={props.selectedProject
                  ? `${displayName(props.selectedProject.project_id, props.selectedProject.display_name)} · 项目总结`
                  : '项目总结'}
                extra={props.selectedProject
                  ? <Text type="secondary" copyable>{props.selectedProject.project_id}</Text>
                  : null}
                open={Boolean(props.selectedProject)}
                onClose={props.onCloseProject}
                width="min(960px, calc(100vw - 48px))"
                destroyOnHidden
              >
                <MemoryTable
                  items={props.projectMemories}
                  loading={props.projectMemoriesLoading}
                  emptyText="该项目尚未形成项目总结"
                  page={props.projectMemoryPage}
                  pageSize={props.projectMemoryPageSize}
                  hasMore={props.projectMemoryHasMore}
                  onPageChange={props.onProjectMemoryPageChange}
                  scrollY="calc(100vh - 250px)"
                />
              </Drawer>
            </div>
          ),
        },
        {
          key: 'threads',
          label: '线程',
          children: (
            <div className="engine-agent-thread-pane">
              {props.selectedConversation ? (
                <div className="engine-agent-thread-detail">
                  <Button
                    type="text"
                    className="engine-thread-back"
                    icon={<ArrowLeftOutlined />}
                    onClick={props.onCloseConversation}
                  >
                    返回线程列表
                  </Button>
                  <ThreadDetailWorkspace
                    {...props}
                    showMemories={false}
                    title={props.selectedConversation.project_subject_id
                      ? conversationProjectName(props.selectedConversation)
                      : conversationKindLabel(props.selectedConversation.thread_kind)}
                    conversationId={props.selectedConversation.conversation_id ?? props.selectedConversation.thread_id}
                    conversationKind={props.selectedConversation.project_subject_id
                      ? conversationKindLabel(props.selectedConversation.thread_kind)
                      : undefined}
                    latestRecordAt={props.selectedConversation.record_count > 0
                      ? props.selectedConversation.updated_at
                      : undefined}
                  />
                </div>
              ) : (
                <Card className="engine-data-card" title="沟通层与执行层">
                  <Table<EngineAgentConversation>
                    className="engine-fill-table"
                    rowKey={(conversation) => [
                      conversation.thread_id,
                      conversation.project_subject_id ?? '',
                      conversation.conversation_id ?? '',
                    ].join('::')}
                    dataSource={props.conversations}
                    loading={props.conversationsLoading}
                    columns={conversationColumns(props.onSelectConversation)}
                    pagination={{
                      current: props.conversationPage,
                      pageSize: props.conversationPageSize,
                      total: conversationTotal,
                      showSizeChanger: true,
                      pageSizeOptions: [20, 50, 100],
                      onChange: props.onConversationPageChange,
                      showLessItems: true,
                    }}
                    scroll={{ x: 1080, y: 'calc(100vh - 470px)' }}
                    locale={{ emptyText: '该 Agent 尚无线程记录' }}
                  />
                </Card>
              )}
            </div>
          ),
        },
      ];

  return (
    <div className="engine-agent-workspace">
      <Card
        className="engine-data-card engine-agent-detail-card"
        title={displayName(agent.agent_id, agent.display_name)}
        extra={(
          <Space>
            <Text type="secondary" copyable>{agent.agent_subject_id}</Text>
            <Button icon={<ArrowLeftOutlined />} onClick={props.onCloseAgent}>
              返回 Agent 列表
            </Button>
          </Space>
        )}
      >
        <Descriptions className="engine-agent-summary" size="small" column={{ xs: 1, sm: 2, lg: 3 }}>
          <Descriptions.Item label="用户">
            {tenantDisplayText(agent.tenant_id, props.tenantLabelsById ?? {})}
          </Descriptions.Item>
          <Descriptions.Item label="来源">{agent.source_id}</Descriptions.Item>
          <Descriptions.Item label="最近活动">{toLocal(agent.updated_at)}</Descriptions.Item>
        </Descriptions>
        <Tabs
          className="engine-data-detail-tabs engine-agent-detail-tabs"
          activeKey={activeTab}
          onChange={(key) => {
            setActiveTab(key);
            props.onAgentTabChange(key as 'memories' | 'projects' | 'threads');
          }}
          items={detailItems}
        />
      </Card>
    </div>
  );
}
