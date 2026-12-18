// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';

import type { EngineSummary } from '../../../types';
import { ThreadReadingPane } from './ThreadReadingPane';

const summary: EngineSummary = {
  id: 'summary-1',
  tenant_id: 'tenant-1',
  source_id: 'chatos',
  thread_id: 'thread-1',
  subject_id: 'agent:example',
  summary_type: 'thread_incremental',
  level: 0,
  summary_text: 'current_goal: 梳理产品方案\ninternal_fact_key: 完成方案初稿',
  source_record_count: 12,
  status: 'done',
  rollup_status: 'pending',
  subject_memory_summarized: 0,
  created_at: '2026-12-02T01:00:00Z',
  updated_at: '2026-12-02T01:00:00Z',
};

function renderSummaries(items: EngineSummary[]) {
  return render(<ThreadReadingPane summaries props={{
    threadRecords: [],
    threadRecordsLoading: false,
    threadRecordPage: 1,
    threadRecordPageSize: 20,
    threadRecordTotal: 0,
    threadRecordMaxReachablePage: 1,
    onThreadRecordPageChange: vi.fn(),
    threadSummaries: items,
    threadDetailLoading: false,
    threadSummaryPage: 1,
    threadSummaryPageSize: 10,
    threadSummaryHasMore: false,
    threadSummaryMaxReachablePage: 1,
    onThreadSummaryPageChange: vi.fn(),
  }} />);
}

describe('thread summary reading pane', () => {
  it('renders structured facts and loads raw data only when technical details open', async () => {
    const { container } = renderSummaries([{
      ...summary,
      structured_payload: {
        current_goal: '梳理产品方案',
        completed: [{ fact_id: 'fact-1', value: '完成方案初稿' }],
      },
    }]);
    fireEvent.click(screen.getByText('查看详情'));

    expect(screen.getByRole('heading', { name: '已完成' })).toBeTruthy();
    expect(screen.getByText('完成方案初稿')).toBeTruthy();
    expect(container.querySelector('pre')).toBeNull();
    expect(container.textContent).not.toContain('internal_fact_key');

    fireEvent.click(screen.getByText('技术详情（原始数据）'));
    await waitFor(() => expect(container.querySelector('pre')?.textContent).toContain('internal_fact_key'));
  });

  it('keeps older summaries readable when they have only plain text', () => {
    renderSummaries([{ ...summary, summary_text: '旧会话总结\n保留原有段落' }]);
    fireEvent.click(screen.getByText('查看详情'));
    expect(screen.getByText('旧会话总结 保留原有段落', { selector: 'p' }).textContent)
      .toBe('旧会话总结\n保留原有段落');
  });
});
