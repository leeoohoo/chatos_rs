// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

import { App, Button, Card, DatePicker, Input, Select, Space, Table, Tag } from 'antd';
import { useState } from 'react';

import { api } from '../../api';
import type { DreamInference, DreamObservation, DreamOperation, DreamReviewOperation, DreamReviewPair, DreamScope, DreamVersion, ReliabilityScope } from '../../types';

const operationLabels: Record<DreamOperation, string> = {
  pause: '暂停',
  resume: '恢复',
  requeue: '重新整理',
  withdraw: '撤回发布',
};

const adjudicationLabels: Record<DreamVersion['adjudication_status'], string> = {
  pending: '等待派发',
  ready: '待比较',
  running: '比较中',
  done: '已比较',
  failed: '比较失败',
};

const reviewLabels: Record<DreamReviewOperation, string> = {
  equivalent: '确认同一事实',
  distinct: '保留为独立事实',
  conflict: '保留为冲突',
  left_superseded: '右侧更新左侧状态',
  right_superseded: '左侧更新右侧状态',
  rollback: '撤销本次人工判定',
};

const relationLabels: Record<DreamReviewPair['relation'], string> = {
  equivalent: '同一事实',
  distinct: '独立事实',
  conflict: '有冲突',
  state_change: '状态更新',
  review: '待人工复核',
};

function renderValue(value: unknown) {
  return typeof value === 'string' ? value : JSON.stringify(value);
}

function renderQueueAge(start: string | null, end = Date.now()) {
  if (!start) return '—';
  const seconds = Math.max(0, Math.floor((end - Date.parse(start)) / 1000));
  if (seconds < 60) return `${seconds} 秒`;
  const minutes = Math.floor(seconds / 60);
  if (minutes < 60) return `${minutes} 分钟`;
  return `${Math.floor(minutes / 60)} 小时 ${minutes % 60} 分钟`;
}

function renderTokenRate(rate: number | null) {
  return rate?.toLocaleString('zh-CN', { maximumFractionDigits: 1 }) ?? '—';
}

function reviewOptions(pair: DreamReviewPair) {
  const operations: DreamReviewOperation[] = ['equivalent', 'distinct'];
  if (pair.left_scope === pair.right_scope) {
    operations.push('conflict');
    if (pair.left_key === pair.right_key && pair.left_at && pair.right_at) {
      const leftTime = Date.parse(pair.left_at);
      const rightTime = Date.parse(pair.right_at);
      if (leftTime < rightTime) operations.push('left_superseded');
      if (leftTime > rightTime) operations.push('right_superseded');
    }
  }
  if (pair.basis === 'operator') operations.push('rollback');
  return operations.map((value) => ({ value, label: reviewLabels[value] }));
}

export function DreamSection({ resolveScope }: { resolveScope: () => Promise<ReliabilityScope> }) {
  const { message, modal } = App.useApp();
  const [loadedScope, setLoadedScope] = useState<ReliabilityScope | null>(null);
  const [scopes, setScopes] = useState<DreamScope[]>([]);
  const [inference, setInference] = useState<DreamInference[] | null>(null);
  const [selected, setSelected] = useState<DreamScope | null>(null);
  const [versions, setVersions] = useState<DreamVersion[]>([]);
  const [observations, setObservations] = useState<DreamObservation[]>([]);
  const [pairs, setPairs] = useState<DreamReviewPair[]>([]);
  const [factKey, setFactKey] = useState('');
  const [asOf, setAsOf] = useState<string>();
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
    setInference(null);
    setSelected(null);
    setVersions([]);
    setObservations([]);
    setPairs([]);
  });
  const readDetails = async (row: DreamScope, scope: ReliabilityScope) => {
    const [nextVersions, nextObservations, nextPairs] = await Promise.all([
      api.listDreamVersions(row.scope_id, scope),
      api.readDreamTimeline(row.scope_id, { ...scope, fact_key: factKey.trim() || undefined, as_of: asOf }),
      api.listDreamReviewPairs(row.scope_id, scope),
    ]);
    setVersions(nextVersions);
    setObservations(nextObservations);
    setPairs(nextPairs);
    setSelected(row);
  };
  const inspect = (row: DreamScope) => void execute(async () => {
    if (!loadedScope) return;
    await readDetails(row, loadedScope);
  });
  const review = (pair: DreamReviewPair, operation: DreamReviewOperation) => {
    if (!loadedScope || !selected || selected.published_revision === null) return;
    const scope = loadedScope;
    const row = selected;
    const revision = selected.published_revision;
    const details = reason.trim();
    if ([...details].length < 8) {
      message.warning('请填写至少 8 个字符的操作原因');
      return;
    }
    modal.confirm({
      title: reviewLabels[operation],
      content: <Space direction="vertical">
        <div>{renderValue(pair.left_value)}</div>
        <div>{renderValue(pair.right_value)}</div>
      </Space>,
      onOk: () => execute(async () => {
        await api.reviewDreamPair(row.scope_id, {
          ...scope,
          expected_published_revision: revision,
          left_fact_id: pair.left_fact_id,
          right_fact_id: pair.right_fact_id,
          expected_decision: pair.policy_revision,
          operation,
          reason: details,
        });
        await readDetails(row, scope);
        setReason('');
        message.success('已记录复核决定');
      }),
    });
  };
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
        if (selected?.scope_id === row.scope_id) {
          setSelected(null);
          setObservations([]);
          setPairs([]);
        }
        setReason('');
        message.success(`已${operationLabels[operation]}`);
      }),
    });
  };

  return <Space direction="vertical" size={16} style={{ width: '100%' }}>
    <Space wrap>
      <Button type="primary" loading={loading} onClick={load}>加载做梦范围</Button>
      <Button loading={loading} disabled={!loadedScope} onClick={() => {
        if (loadedScope) void execute(async () => setInference(await api.readDreamInference(loadedScope)));
      }}>查看推理用量</Button>
      <Input aria-label="做梦操作原因" placeholder="操作原因" value={reason} maxLength={512}
        onChange={(event) => setReason(event.target.value)} style={{ width: 340 }} />
    </Space>
    {inference && <Card title="近 24 小时推理用量 · 每千条新增事实" size="small">
      <Table rowKey={(row) => `${row.provider}/${row.model_id}`} dataSource={inference}
        pagination={false} size="small" columns={[
          { title: '模型', render: (_value, row) => `${row.provider} / ${row.model_id}` },
          { title: '返回用量 / 请求', render: (_value, row) => `${row.usage_reported} / ${row.requests}` },
          { title: '新增事实', dataIndex: 'new_facts' },
          { title: '未缓存输入 token', dataIndex: 'uncached_tokens_per_1000', render: renderTokenRate },
          { title: '缓存输入 token', dataIndex: 'cached_tokens_per_1000', render: renderTokenRate },
          { title: '输出 token', dataIndex: 'output_tokens_per_1000', render: renderTokenRate },
        ]} />
    </Card>}
    <Table rowKey="scope_id" dataSource={scopes} loading={loading} scroll={{ x: 1100 }} columns={[
      { title: '范围', dataIndex: 'scope_key' },
      { title: '类型', dataIndex: 'scope_kind', width: 110 },
      { title: '项目', dataIndex: 'project_partition_key' },
      { title: '输入版本', dataIndex: 'input_revision', width: 100 },
      { title: '发布版本', dataIndex: 'published_revision', width: 100, render: (value) => value ?? '未发布' },
      { title: '已等待', width: 125, render: (_value, row) => renderQueueAge(row.pending_since) },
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
        { title: '语义比较', dataIndex: 'adjudication_status', render: (value: DreamVersion['adjudication_status']) => adjudicationLabels[value] },
        { title: '整理等待时间', render: (_value, row) => renderQueueAge(row.pending_since, Date.parse(row.published_at)) },
        { title: '发布时间', dataIndex: 'published_at' },
      ]} />
      <Space wrap>
        <Input aria-label="事实键" placeholder="事实键" value={factKey}
          onChange={(event) => setFactKey(event.target.value)} />
        <DatePicker showTime aria-label="有效时间" placeholder="选择历史时点"
          onChange={(value) => setAsOf(value?.toISOString())} />
        <Button loading={loading} onClick={() => inspect(selected)}>查询事实时间线</Button>
      </Space>
      <Table rowKey="fact_id" dataSource={observations} scroll={{ x: 1200 }} columns={[
        { title: '事实键', dataIndex: 'fact_key' },
        { title: '值', dataIndex: 'value', render: renderValue },
        { title: '观测时间', dataIndex: 'observed_at', render: (value) => value ?? '未记录' },
        { title: '到期时间', dataIndex: 'expires_at', render: (value) => value ?? '—' },
        { title: '状态', render: (_value, row) => {
          if (row.state === 'superseded') return <Tag>已更新</Tag>;
          if (row.state === 'expired') return <Tag>已到期</Tag>;
          if (row.conflicts_with.length) return <Tag color="warning">有冲突</Tag>;
          if (row.state === 'uncertain') return <Tag color="warning">待确认</Tag>;
          return <Tag color="success">有效</Tag>;
        } },
        { title: '替换', dataIndex: 'replaces', render: (ids: string[]) => ids.join(', ') },
        { title: '冲突', dataIndex: 'conflicts_with', render: (ids: string[]) => ids.join(', ') },
        { title: '证据', dataIndex: 'source_refs', render: (ids: string[]) => ids.join(', ') },
      ]} />
      <Card title="事实关系复核" size="small">
        <Table rowKey={(pair) => `${pair.left_fact_id}/${pair.right_fact_id}`} dataSource={pairs} scroll={{ x: 1050 }} columns={[
          { title: '左侧证据', render: (_value, pair) => <Space direction="vertical" size={2}>
            <span>{pair.left_key} · {renderValue(pair.left_value)}</span>
            <span>{pair.left_at ?? '时间未知'} · {pair.left_confidence}</span>
            <code>{pair.left_refs.join(', ')}</code>
          </Space> },
          { title: '右侧证据', render: (_value, pair) => <Space direction="vertical" size={2}>
            <span>{pair.right_key} · {renderValue(pair.right_value)}</span>
            <span>{pair.right_at ?? '时间未知'} · {pair.right_confidence}</span>
            <code>{pair.right_refs.join(', ')}</code>
          </Space> },
          { title: '当前判定', render: (_value, pair) => <Space wrap>
            <Tag>{relationLabels[pair.relation]}</Tag>
            <Tag>{pair.basis === 'operator' ? '人工' : '模型'}</Tag>
            {pair.from_fact_id && <span>{pair.from_fact_id === pair.left_fact_id ? '左 → 右' : '右 → 左'}</span>}
          </Space> },
          { title: '复核', render: (_value, pair) => <Select<DreamReviewOperation>
            aria-label="复核事实关系" value={undefined} placeholder="选择判定"
            disabled={loading} style={{ width: 200 }}
            options={reviewOptions(pair)} onChange={(operation) => review(pair, operation)} /> },
        ]} />
      </Card>
    </Card>}
  </Space>;
}
