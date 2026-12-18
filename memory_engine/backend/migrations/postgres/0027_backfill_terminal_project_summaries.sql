-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

-- Older thread summaries covered terminal Task records before that signal was
-- copied into summary metadata. Restore the signal from immutable coverage so
-- completed Tasks can be merged into their project summary exactly once.
WITH terminal_summaries AS (
    SELECT DISTINCT summary.tenant_id, summary.source_id, summary.id
    FROM engine_summaries summary
    JOIN engine_summary_record_coverage coverage
      ON coverage.tenant_id=summary.tenant_id
     AND coverage.source_id=summary.source_id
     AND coverage.summary_id=summary.id
     AND coverage.status='active'
    JOIN engine_records record
      ON record.tenant_id=coverage.tenant_id
     AND record.source_id=coverage.source_id
     AND record.id=coverage.record_id
    WHERE summary.recall_eligible
      AND summary.status='done'
      AND summary.summary_type='thread_incremental'
      AND summary.subject_memory_summarized=0
      AND COALESCE(
          (record.data->'metadata'->>'memory_terminal_summary_requested')::boolean,
          false
      )
      AND NOT COALESCE(
          (summary.data->'metadata'->>'terminal_memory_merge_requested')::boolean,
          false
      )
)
UPDATE engine_summaries summary
SET data=jsonb_set(
        jsonb_set(
            summary.data,
            '{metadata}',
            COALESCE(summary.data->'metadata', '{}'::jsonb)
                || '{"terminal_memory_merge_requested":true}'::jsonb,
            true
        ),
        '{updated_at}',
        to_jsonb(to_char(
            CURRENT_TIMESTAMP AT TIME ZONE 'UTC',
            'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'
        )),
        true
    ),
    updated_at=now()
FROM terminal_summaries terminal
WHERE summary.tenant_id=terminal.tenant_id
  AND summary.source_id=terminal.source_id
  AND summary.id=terminal.id;

-- The regular reconciler would discover this work eventually; arm affected
-- project scopes now so the release repairs visible project summaries promptly.
UPDATE engine_subject_memory_scopes scope
SET subject_memory_dispatch_version=scope.subject_memory_dispatch_version + 1,
    subject_memory_dispatch_pending=true,
    subject_memory_dispatch_requested_at=now(),
    subject_memory_dispatch_last_error=NULL,
    updated_at=now()
WHERE scope.status='active'
  AND scope.memory_type='project_summary'
  AND scope.subject_memory_dispatch_consumed_version >= scope.subject_memory_dispatch_version
  AND COALESCE(scope.subject_memory_dispatch_dead_letter_version, -1)
      < scope.subject_memory_dispatch_version
  AND EXISTS (
      SELECT 1
      FROM engine_summaries summary
      WHERE summary.tenant_id=scope.tenant_id
        AND summary.source_id=scope.source_id
        AND summary.project_partition_key=scope.subject_id
        AND summary.recall_eligible
        AND summary.status='done'
        AND summary.summary_type='thread_incremental'
        AND NOT (scope.scope_key=ANY(summary.subject_memory_scope_keys))
        AND COALESCE(
            (summary.data->'metadata'->>'terminal_memory_merge_requested')::boolean,
            false
        )
  );
