// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

import { Card, Collapse, Descriptions, Empty, Space, Tag, Typography } from 'antd';

import type { EngineSubjectMemory } from '../../../types';
import { formatStructuredText, isObjectRecord, statusColor, toLocal } from '../../utils';

const { Paragraph, Text, Title } = Typography;

const FACT_COLLECTIONS = [
  ['completed', '已完成'],
  ['decisions', '关键决策'],
  ['open_items', '待办事项'],
  ['blockers', '阻塞问题'],
  ['artifacts', '相关产物'],
  ['constraints', '约束条件'],
  ['stable_preferences', '稳定偏好'],
  ['uncertainties', '待确认信息'],
] as const;

type MemoryFact = {
  key: string;
  value: string;
  confidence?: string;
  status?: string;
  sourceRefs: string[];
};

export type MemoryFactSection = {
  key: string;
  label: string;
  facts: MemoryFact[];
};

function textValue(value: unknown): string | undefined {
  if (typeof value === 'string') return value.trim() || undefined;
  if (value === null || value === undefined) return undefined;
  return formatStructuredText(value).trim() || undefined;
}

function confidenceLabel(value?: string): string | undefined {
  switch (value) {
    case 'explicit_user':
      return '用户明确说明';
    case 'tool_evidence':
      return '工具证据';
    case 'model_inference':
      return '模型推断';
    case 'uncertain':
      return '尚不确定';
    default:
      return value;
  }
}

export function memoryFactSections(
  memory: Pick<EngineSubjectMemory, 'structured_payload'>,
): MemoryFactSection[] {
  const payload = isObjectRecord(memory.structured_payload) ? memory.structured_payload : null;
  if (!payload) return [];

  return FACT_COLLECTIONS.flatMap(([key, label]) => {
    const values = payload[key];
    if (!Array.isArray(values)) return [];
    const facts = values.flatMap<MemoryFact>((value, index) => {
      if (!isObjectRecord(value)) return [];
      const renderedValue = textValue(value.value);
      if (!renderedValue) return [];
      const sourceRefs = Array.isArray(value.source_refs)
        ? value.source_refs.filter((item): item is string => typeof item === 'string' && Boolean(item.trim()))
        : [];
      return [{
        key: textValue(value.fact_id) ?? `${key}-${index}`,
        value: renderedValue,
        confidence: confidenceLabel(textValue(value.confidence)),
        status: textValue(value.status),
        sourceRefs,
      }];
    });
    return facts.length > 0 ? [{ key, label, facts }] : [];
  });
}

function MemoryFactCard({ fact }: { fact: MemoryFact }) {
  return (
    <Card size="small" className="engine-memory-fact-card">
      <Paragraph className="engine-memory-fact-value">{fact.value}</Paragraph>
      {(fact.confidence || fact.status) && (
        <Space size={6} wrap>
          {fact.confidence && <Tag>{fact.confidence}</Tag>}
          {fact.status && <Tag color={statusColor(fact.status)}>{fact.status}</Tag>}
        </Space>
      )}
      {fact.sourceRefs.length > 0 && (
        <details className="engine-memory-source-refs">
          <summary>证据来源（{fact.sourceRefs.length}）</summary>
          <div>
            {fact.sourceRefs.map((sourceRef) => (
              <Text key={sourceRef} type="secondary" copyable>{sourceRef}</Text>
            ))}
          </div>
        </details>
      )}
    </Card>
  );
}

export function MemoryDetail({ memory }: { memory: EngineSubjectMemory }) {
  const payload = isObjectRecord(memory.structured_payload) ? memory.structured_payload : null;
  const currentGoal = payload ? textValue(payload.current_goal) : undefined;
  const sections = memoryFactSections(memory);
  const hasStructuredContent = Boolean(currentGoal || sections.length > 0);

  return (
    <div className="engine-memory-detail">
      {currentGoal && (
        <Card size="small" className="engine-memory-goal-card" title="当前目标">
          <Paragraph>{currentGoal}</Paragraph>
        </Card>
      )}

      {sections.map((section) => (
        <section key={section.key} className="engine-memory-fact-section">
          <Title level={5}>{section.label}</Title>
          <div className="engine-memory-fact-grid">
            {section.facts.map((fact) => <MemoryFactCard key={fact.key} fact={fact} />)}
          </div>
        </section>
      ))}

      {!hasStructuredContent && (
        memory.text?.trim()
          ? <Card size="small"><Paragraph className="engine-memory-plain-text">{memory.text}</Paragraph></Card>
          : <Empty image={Empty.PRESENTED_IMAGE_SIMPLE} description="这条记忆没有可展示的内容" />
      )}

      <Collapse
        ghost
        className="engine-memory-technical"
        items={[{
          key: 'technical',
          label: '技术信息',
          children: (
            <Space direction="vertical" size={16} style={{ width: '100%' }}>
              <Descriptions size="small" column={{ xs: 1, sm: 2, lg: 3 }}>
                <Descriptions.Item label="记忆 ID"><Text copyable>{memory.id}</Text></Descriptions.Item>
                <Descriptions.Item label="记忆类型">{memory.memory_type}</Descriptions.Item>
                <Descriptions.Item label="层级">{memory.level}</Descriptions.Item>
                <Descriptions.Item label="状态"><Tag color={statusColor(memory.status)}>{memory.status}</Tag></Descriptions.Item>
                <Descriptions.Item label="汇总状态">{memory.rollup_status}</Descriptions.Item>
                <Descriptions.Item label="最近更新">{toLocal(memory.updated_at)}</Descriptions.Item>
                <Descriptions.Item label="记忆键" span={3}><Text copyable>{memory.memory_key}</Text></Descriptions.Item>
              </Descriptions>
              {payload && <pre className="engine-record-modal-pre">{formatStructuredText(payload)}</pre>}
            </Space>
          ),
        }]}
      />
    </div>
  );
}
