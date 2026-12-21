import { useState } from 'react';
import {
  App as AntdApp,
  Button,
  Card,
  Col,
  Input,
  InputNumber,
  Modal,
  Row,
  Space,
  Statistic,
  Table,
  Tag,
  Typography,
} from 'antd';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { api } from './api';
import type { QueueOperationsStream } from './types';

type QueueOperationsPanelProps = {
  environment: string;
};

export function QueueOperationsPanel({ environment }: QueueOperationsPanelProps) {
  const { message } = AntdApp.useApp();
  const queryClient = useQueryClient();
  const [replayTarget, setReplayTarget] = useState<QueueOperationsStream | null>(null);
  const [replayItemId, setReplayItemId] = useState('');
  const [replayVersion, setReplayVersion] = useState<number | null>(null);
  const [replayReason, setReplayReason] = useState('');
  const query = useQuery({
    queryKey: ['config-center', 'queue-operations', environment],
    queryFn: () => api.queueOperations(environment),
    refetchInterval: 10000,
  });
  const streams = query.data?.streams.filter((stream) => stream.service !== 'memory-engine') || [];
  const unavailable = streams.filter((stream) => !stream.runtime.available).length;
  const deadLetters = streams.reduce(
    (total, stream) => total + queueRuntime(stream, 'dead_letter').messages,
    0,
  );
  const mainBacklog = streams.reduce(
    (total, stream) => total + queueRuntime(stream, 'main').messages,
    0,
  );
  const consumerGaps = streams.filter((stream) => {
    const main = queueRuntime(stream, 'main');
    return main.messages > 0 && main.consumers === 0;
  }).length;
  const replay = useMutation({
    mutationFn: () =>
      api.replayQueueItem(environment, {
        service: replayTarget?.service || '',
        stream: replayTarget?.stream || '',
        item_id: replayItemId.trim(),
        version: replayVersion || undefined,
        reason: replayReason.trim(),
      }),
    onSuccess: async (result) => {
      message.success(
        result.dead_letter_archived
          ? '重放已入队，旧死信已归档'
          : '重放已入队，旧死信待归档',
      );
      setReplayTarget(null);
      setReplayItemId('');
      setReplayVersion(null);
      setReplayReason('');
      await queryClient.invalidateQueries({ queryKey: ['config-center', 'queue-operations', environment] });
      await queryClient.invalidateQueries({ queryKey: ['config-center', 'audit'] });
    },
    onError: (error: Error) => message.error(error.message),
  });

  return (
    <Space direction="vertical" size="large" style={{ width: '100%' }}>
      <Row gutter={[16, 16]}>
        <Col xs={24} md={6}>
          <Card>
            <Statistic title="生效 Revision" value={query.data?.revision || 0} />
          </Card>
        </Col>
        <Col xs={24} md={6}>
          <Card>
            <Statistic
              title="主队列积压"
              value={mainBacklog}
              valueStyle={{ color: mainBacklog > 0 ? '#d97706' : '#15803d' }}
            />
          </Card>
        </Col>
        <Col xs={24} md={6}>
          <Card>
            <Statistic
              title="DLQ 消息"
              value={deadLetters}
              valueStyle={{ color: deadLetters > 0 ? '#b42318' : '#15803d' }}
            />
          </Card>
        </Col>
        <Col xs={24} md={6}>
          <Card>
            <Statistic
              title="异常流"
              value={unavailable + consumerGaps}
              valueStyle={{ color: unavailable + consumerGaps > 0 ? '#b42318' : '#15803d' }}
            />
          </Card>
        </Col>
      </Row>
      <Card
        title="统一异步流状态"
        extra={
          <Typography.Text type="secondary">
            每 10 秒刷新，仅使用 {environment} 当前生效配置
          </Typography.Text>
        }
      >
        <Table
          rowKey={(stream) => `${stream.service}:${stream.stream}`}
          loading={query.isLoading || query.isFetching}
          dataSource={streams}
          pagination={false}
          scroll={{ x: 1050 }}
          columns={[
            { title: '服务', dataIndex: 'service', width: 170 },
            { title: '异步流', dataIndex: 'stream', width: 170, render: (value) => <Tag>{value}</Tag> },
            {
              title: '状态',
              width: 120,
              render: (_, stream) => queueHealthTag(stream),
            },
            {
              title: '主队列',
              width: 240,
              render: (_, stream) => queueCell(stream.main_queue, queueRuntime(stream, 'main')),
            },
            {
              title: '延迟重试',
              width: 220,
              render: (_, stream) => queueCell(stream.retry_queue, queueRuntime(stream, 'retry')),
            },
            {
              title: '死信队列',
              width: 240,
              render: (_, stream) =>
                queueCell(stream.dead_letter_queue, queueRuntime(stream, 'dead_letter'), true),
            },
            {
              title: '操作',
              fixed: 'right',
              width: 110,
              render: (_, stream) => {
                const supported =
                  (stream.service === 'plugin-management' && stream.stream === 'catalog_sync');
                return (
                  <Button
                    danger
                    size="small"
                    disabled={!supported || queueRuntime(stream, 'dead_letter').messages === 0}
                    onClick={() => {
                      setReplayTarget(stream);
                      setReplayItemId('');
                      setReplayVersion(null);
                      setReplayReason('');
                    }}
                  >
                    人工重放
                  </Button>
                );
              },
            },
          ]}
        />
      </Card>
      <Modal
        title="人工重放 Plugin Catalog 死信"
        open={Boolean(replayTarget)}
        okText="确认重放"
        cancelText="取消"
        confirmLoading={replay.isPending}
        okButtonProps={{
          danger: true,
          disabled:
            replayItemId.trim().length === 0 ||
            replayReason.trim().length < 8 ||
            (replayTarget?.service === 'plugin-management' && !replayVersion),
        }}
        onCancel={() => setReplayTarget(null)}
        onOk={() => replay.mutate()}
      >
        <Space direction="vertical" size="middle" style={{ width: '100%' }}>
          <Typography.Text type="secondary">
            仅恢复 Marketplace ID 和旧版本完全匹配的目录任务，确认新版本发布后再归档原死信。
          </Typography.Text>
          {replayTarget?.service === 'plugin-management' && (
            <InputNumber
              value={replayVersion}
              onChange={setReplayVersion}
              min={1}
              precision={0}
              placeholder="Dead-letter version"
              style={{ width: '100%' }}
            />
          )}
          <Input
            value={replayItemId}
            onChange={(event) => setReplayItemId(event.target.value)}
            placeholder="Marketplace ID"
          />
          <Input.TextArea
            value={replayReason}
            onChange={(event) => setReplayReason(event.target.value)}
            placeholder="重放原因，至少 8 个字符"
            rows={4}
            maxLength={500}
            showCount
          />
        </Space>
      </Modal>
    </Space>
  );
}

function queueRuntime(stream: QueueOperationsStream, role: 'main' | 'retry' | 'dead_letter') {
  return stream.runtime.queues.find((queue) => queue.role === role) || {
    role,
    name: '',
    messages: 0,
    consumers: 0,
  };
}

function queueHealthTag(stream: QueueOperationsStream) {
  if (!stream.runtime.available) {
    return <Tag color="red">不可观测</Tag>;
  }
  const main = queueRuntime(stream, 'main');
  const deadLetter = queueRuntime(stream, 'dead_letter');
  if (deadLetter.messages > 0) {
    return <Tag color="red">存在死信</Tag>;
  }
  if (main.messages > 0 && main.consumers === 0) {
    return <Tag color="volcano">无消费者</Tag>;
  }
  if (main.messages > 0 || queueRuntime(stream, 'retry').messages > 0) {
    return <Tag color="gold">处理中</Tag>;
  }
  return <Tag color="green">正常</Tag>;
}

function queueCell(
  name: string,
  runtime: { messages: number; consumers: number },
  danger = false,
) {
  return (
    <Space direction="vertical" size={2}>
      <Typography.Text className="queue-name">{name}</Typography.Text>
      <Space size={6}>
        <Tag color={danger && runtime.messages > 0 ? 'red' : runtime.messages > 0 ? 'gold' : 'default'}>
          消息 {runtime.messages}
        </Tag>
        <Tag color={runtime.consumers > 0 ? 'blue' : 'default'}>消费者 {runtime.consumers}</Tag>
      </Space>
    </Space>
  );
}
