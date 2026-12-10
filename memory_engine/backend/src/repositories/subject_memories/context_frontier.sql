-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

WITH scoped AS (
    SELECT m.subject_id,m.level,m.data,m.updated_at,m.id
      FROM engine_subject_memories m
     WHERE m.tenant_id=$1 AND m.source_id=$2 AND m.subject_id=ANY($3)
       AND m.status='active' AND m.recall_eligible
       AND engine_memory_recall_document_visible(m.tenant_id,m.source_id,'subject_memory',m.id) AND m.memory_type='agent_memory'
       AND m.subject_id LIKE 'agent:%'
       AND BTRIM(COALESCE(m.data #>> '{metadata,generation_profile}',''))=$4
), agent AS (
    SELECT DISTINCT ON (subject_id) subject_id,level,data,updated_at,id
     FROM scoped ORDER BY subject_id,level DESC,updated_at DESC,id DESC
), project AS MATERIALIZED (
    SELECT m.subject_id,m.level,m.data,m.updated_at,m.id,
           m.level=0 AND m.rollup_status='pending' AND m.relation_subject_id=m.subject_id AS recent
      FROM engine_subject_memories m
     WHERE m.tenant_id=$1 AND m.source_id=$2 AND m.subject_id=ANY($3)
       AND m.status='active' AND m.recall_eligible
       AND engine_memory_recall_document_visible(m.tenant_id,m.source_id,'subject_memory',m.id) AND m.memory_type='project_summary' AND m.subject_id LIKE 'project:%'
), ranked AS (
    SELECT p.*,
           row_number() OVER w AS overall,
           row_number() OVER (PARTITION BY subject_id,recent ORDER BY updated_at DESC,id DESC) AS recent_rank,
           bool_or(recent) OVER (PARTITION BY subject_id) AS has_recent
      FROM project p
    WINDOW w AS (PARTITION BY subject_id ORDER BY level DESC,updated_at DESC,id DESC)
), combined AS (
    SELECT subject_id,level,data,updated_at,id,'agent'::text AS lane FROM agent
    UNION ALL
    SELECT subject_id,level,data,updated_at,id,'rollup' FROM ranked WHERE overall=1 AND level>0
    UNION ALL
    SELECT subject_id,level,data,updated_at,id,'recent' FROM ranked
     WHERE (recent AND recent_rank<=$5) OR (overall=1 AND level=0 AND NOT COALESCE(has_recent,false))
)
SELECT lane,data FROM combined
 ORDER BY array_position($3,subject_id),level DESC,updated_at DESC,id DESC;
