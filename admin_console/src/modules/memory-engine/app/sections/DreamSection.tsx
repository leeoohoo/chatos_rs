// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

import { App, Button, Card, Input, Space, Table, Tag } from 'antd';
import { useState } from 'react';

import { api } from '../../api';
import type { DreamOperation, DreamScope, DreamVersion, ReliabilityScope } from '../../types';

const operationLabels: Record<DreamOperation, string> = {
  pause: '暂停',
  resume: '恢复',
  requeue: '重新整理',
  withdraw: '撤回发布',
};

export function DreamSection({ resolveScope }: { resolveScope: () => Promise<ReliabilityScope> }) {
  const { message, modal } = App.useApp();
  const [loadedScope, setLoadedScope] = useState<ReliabilityScope | null>(null);
  const [scopes, setScopes] = useState<DreamScope[]>([]);
  const [selected, setSelected] = useState<DreamScope | null>(null);
  const [versions, setVersions] = useState<DreamVersion[]>([]);
  const [reason, setReason] = useState('');
  const [loading, setLoading] = useState(false);

  const execute = async (work: () => Promise<void>) => {
    setLoading(true);
    try {
      await work();
    } catch (error) {
      message.error(error instanceof Error ? error.message : '做梦操作失败');
    } finally {
      setLoading(false);
    }
  };
  const load = () => void execute(async () => {
    const scope = await resolveScope();
    setScopes(await api.listDreamScopes(scope));
    setLoadedScope(scope);
    setSelected(null);
    setVersions([]);
  });
  const inspect = (row: DreamScope) => void execute(async () => {
    if (!loadedScope) return;
    setVersions(await api.listDreamVersions(row.scope_id, loadedScope));
    setSelected(row);
  });
  const operate = (row: DreamScope, operation: DreamOperation) => {
    if (!loadedScope) return;
    const scope = loadedScope;
    const details = reason.trim();
    if ([...details].length < 8) {
      message.warning('请填写至少 8 个字符的操作原因');
      return;
    }
    modal.confirm({
      title: `${operationLabels[operation]}做梦范围`,
      content: row.scope_key,
      okText: operationLabels[operation],
      okButtonProps: { danger: operation === 'withdraw' },
      onOk: () => execute(async () => {
        const result = await api.operateDreamScope(row.scope_id, {
          ...scope,
          expected_input_revision: row.input_revision,
          expected_published_revision: row.published_revision,
          expected_paused: row.paused,
          operation,
          reason: details,
        });
        setScopes((current) => current.map((item) => item.scope_id === row.scope_id ? result.scope : item));
        setReason('');
        message.success(`已${operationLabels[operation]}`);
      }),
    });
  };

  return <Space direction="vertical" size={16} style={{ width: '100%' }}>
    <Space wrap>
      <Button type="primary" loading={loading} onClick={load}>加载做梦范围</Button>
      <Input aria-label="做梦操作原因" placeholder="操作原因" value={reason} maxLength={512}
        onChange={(event) => setReason(event.target.value)} style={{ width: 340 }} />
    </Space>
    <Table rowKey="scope_id" dataSource={scopes} loading={loading} scroll={{ x: 1100 }} columns={[
      { title: '范围', dataIndex: 'scope_key' },
      { title: '类型', dataIndex: 'scope_kind', width: 110 },
      { title: '项目', dataIndex: 'project_partition_key' },
      { title: '输入版本', dataIndex: 'input_revision', width: 100 },
      { title: '发布版本', dataIndex: 'published_revision', width: 100, render: (value) => value ?? '未发布' },
      { title: '状态', width: 110, render: (_value, row) => row.paused
        ? <Tag>已暂停</Tag>
        : row.published_revision === row.input_revision
          ? <Tag color="success">已整理</Tag>
          : <Tag color={row.consecutive_failures ? 'warning' : 'processing'}>待整理</Tag> },
      { title: '操作', render: (_value, row) => <Space>
        <Button size="small" onClick={() => inspect(row)}>版本</Button>
        <Button size="small" disabled={loading} onClick={() => operate(row, row.paused ? 'resume' : 'pause')}>
          {row.paused ? '恢复' : '暂停'}
        </Button>
        <Button size="small" disabled={loading} onClick={() => operate(row, 'requeue')}>重新整理</Button>
        <Button size="small" danger disabled={loading || row.published_revision === null}
          onClick={() => operate(row, 'withdraw')}>撤回发布</Button>
      </Space> },
    ]} />
    {selected && <Card title={`整理历史 · ${selected.scope_key}`}>
      <Table rowKey="input_revision" dataSource={versions} columns={[
        { title: '版本', dataIndex: 'input_revision' },
        { title: '策略', dataIndex: 'policy_revision' },
        { title: '事实数', dataIndex: 'input_count' },
        { title: '归并数', dataIndex: 'merged_count' },
        { title: '发布时间', dataIndex: 'published_at' },
      ]} />
    </Card>}
  </Space>;
}
