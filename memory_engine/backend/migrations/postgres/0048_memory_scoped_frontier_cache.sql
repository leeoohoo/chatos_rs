-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

-- Older compose responses addressed selected records by ID alone. Expire
-- snapshots for sources that could have resolved one ID in both output tables.
INSERT INTO engine_memory_recall_epochs(tenant_id,source_id)
SELECT DISTINCT s.tenant_id,s.source_id
  FROM engine_summaries s
  JOIN engine_subject_memories m USING (tenant_id,source_id,id)
 WHERE s.recall_eligible AND s.status='done'
   AND m.recall_eligible AND m.status='active'
ON CONFLICT (tenant_id,source_id) DO UPDATE
    SET revision=engine_memory_recall_epochs.revision+1;
