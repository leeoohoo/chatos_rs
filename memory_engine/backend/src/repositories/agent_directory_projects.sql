-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

WITH matching_threads AS MATERIALIZED (
    SELECT thread.id, thread.updated_at, labels.project_subject_id
      FROM engine_threads thread
      CROSS JOIN LATERAL (
          SELECT max(label) FILTER (WHERE label LIKE 'project:%') AS project_subject_id
            FROM jsonb_array_elements_text(
                CASE WHEN jsonb_typeof(thread.data->'labels')='array'
                     THEN thread.data->'labels' ELSE '[]'::jsonb END
            ) AS labels(label)
      ) labels
     WHERE thread.tenant_id=$1 AND thread.source_id=$2 AND thread.subject_id=$3
       AND thread.subject_id LIKE 'agent:%'
       AND thread.subject_id NOT IN ('agent:main-chat','agent:main_chat','agent:task-execution','agent:task_execution')
       AND thread.data->'labels' ? 'memory-schema:v2'
       AND thread.data->'labels' ? thread.subject_id
), activity AS (
    SELECT id AS thread_id, project_subject_id, updated_at
      FROM matching_threads WHERE project_subject_id IS NOT NULL
    UNION ALL
    SELECT thread.id, record.project_partition_key, record.created_at
      FROM matching_threads thread JOIN engine_records record
        ON record.tenant_id=$1 AND record.source_id=$2 AND record.thread_id=thread.id
     WHERE record.project_partition_key LIKE 'project:%'
    UNION ALL
    -- Only records predating the verified partition column need metadata decoding.
    SELECT thread.id,
           CASE WHEN legacy.project_id LIKE 'project:%' THEN legacy.project_id
                ELSE 'project:' || legacy.project_id END,
           legacy.created_at
      FROM matching_threads thread CROSS JOIN LATERAL (
          SELECT btrim(record.data #>> '{metadata,memory_project_id}') AS project_id,
                 record.created_at
            FROM engine_records record
           WHERE record.tenant_id=$1 AND record.source_id=$2 AND record.thread_id=thread.id
             AND record.project_partition_key IS NULL
           OFFSET 0
      ) legacy
     WHERE nullif(legacy.project_id,'') IS NOT NULL
), projects AS (
    SELECT project_subject_id, count(DISTINCT thread_id) AS thread_count,
           max(updated_at) AS updated_at
      FROM activity GROUP BY project_subject_id
)
SELECT $1::text AS tenant_id, $2::text AS source_id, project.project_subject_id,
       nullif(btrim(subject.data->>'display_name'),'') AS display_name,
       project.thread_count, memory.memory_count,
       greatest(project.updated_at,memory.updated_at) AS updated_at
  FROM projects project
  LEFT JOIN engine_subjects subject
    ON subject.tenant_id=$1 AND subject.source_id=$2 AND subject.subject_id=project.project_subject_id
  CROSS JOIN LATERAL (
      SELECT count(*) AS memory_count, max(memory.updated_at) AS updated_at
        FROM engine_subject_memories memory
       WHERE memory.tenant_id=$1 AND memory.source_id=$2 AND memory.subject_id=project.project_subject_id
         AND memory.memory_type='project_summary' AND memory.status='active'
  ) memory
 ORDER BY updated_at DESC, project.project_subject_id ASC
