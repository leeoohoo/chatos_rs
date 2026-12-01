// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

import { describe, expect, it } from 'vitest';

import type { EngineSubjectMemory } from '../../../types';
import { memoryFactSections } from './MemoryDetail';

const memory: EngineSubjectMemory = {
  id: 'memory-1',
  tenant_id: 'tenant-1',
  source_id: 'chatos',
  subject_id: 'agent:jiguli',
  memory_key: 'agent-memory-1',
  memory_type: 'agent_memory',
  text: 'Rendered fallback',
  level: 0,
  status: 'active',
  rollup_status: 'pending',
  created_at: '2026-11-04T00:00:00Z',
  updated_at: '2026-11-04T00:00:00Z',
  structured_payload: {
    completed: [{
      fact_id: 'fact-1',
      value: '已完成生产发布',
      confidence: 'tool_evidence',
      status: 'active',
      source_refs: ['summary-1'],
    }],
    open_items: [],
  },
};

describe('memoryFactSections', () => {
  it('turns structured memory facts into readable, labeled sections', () => {
    expect(memoryFactSections(memory)).toEqual([{
      key: 'completed',
      label: '已完成',
      facts: [{
        key: 'fact-1',
        value: '已完成生产发布',
        confidence: '工具证据',
        status: 'active',
        sourceRefs: ['summary-1'],
      }],
    }]);
  });
});
