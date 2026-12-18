-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

-- Select the authorized frontier and read its eligible facts in one statement.
WITH thread_eligible AS NOT MATERIALIZED (
    SELECT data,level,created_at,id,payload_schema,structured_payload
      FROM engine_summaries
     WHERE (tenant_id,source_id,thread_id,project_partition_key)=($1,$2,$3,$4)
       AND summary_type='thread_incremental' AND status='done' AND recall_eligible
       AND engine_memory_recall_document_visible(tenant_id,source_id,'thread_summary',id)
), thread_frontier AS (
    (SELECT 'thread_rollup'::text AS lane,t.* FROM thread_eligible t
      WHERE level>0 ORDER BY level DESC,created_at DESC,id DESC LIMIT 1)
    UNION ALL
    (SELECT 'thread_recent',t.* FROM thread_eligible t
      WHERE level=0 ORDER BY created_at DESC,id DESC LIMIT $5)
), agent AS (
    SELECT DISTINCT ON (m.subject_id)
           m.subject_id,m.level,m.data,m.updated_at,m.id,m.payload_schema,m.structured_payload,m.memory_key
      FROM engine_subject_memories m
     WHERE m.tenant_id=$1 AND m.source_id=$2 AND m.subject_id=ANY($6)
       AND m.status='active' AND m.recall_eligible
       AND engine_memory_recall_document_visible(m.tenant_id,m.source_id,'subject_memory',m.id)
       AND m.memory_type='agent_memory'
       AND m.subject_id LIKE 'agent:%'
       AND BTRIM(COALESCE(m.data #>> '{metadata,generation_profile}',''))=$7
     ORDER BY m.subject_id,m.level DESC,m.updated_at DESC,m.id DESC
), project AS MATERIALIZED (
    SELECT m.subject_id,m.level,m.data,m.updated_at,m.id,m.payload_schema,m.structured_payload,m.memory_key,
           m.level=0 AND m.rollup_status='pending' AND m.relation_subject_id=m.subject_id AS recent
      FROM engine_subject_memories m
     WHERE m.tenant_id=$1 AND m.source_id=$2 AND m.subject_id=ANY($6)
       AND m.status='active' AND m.recall_eligible
       AND engine_memory_recall_document_visible(m.tenant_id,m.source_id,'subject_memory',m.id)
       AND m.memory_type='project_summary' AND m.subject_id LIKE 'project:%'
), ranked AS (
    SELECT p.*,
           row_number() OVER w AS overall,
           row_number() OVER (PARTITION BY subject_id,recent ORDER BY updated_at DESC,id DESC) AS recent_rank,
           bool_or(recent) OVER (PARTITION BY subject_id) AS has_recent
      FROM project p
    WINDOW w AS (PARTITION BY subject_id ORDER BY level DESC,updated_at DESC,id DESC)
), subject_frontier AS (
    SELECT agent.*,'agent'::text AS lane FROM agent
    UNION ALL
    SELECT subject_id,level,data,updated_at,id,payload_schema,structured_payload,memory_key,'rollup'
      FROM ranked WHERE overall=1 AND level>0
    UNION ALL
    SELECT subject_id,level,data,updated_at,id,payload_schema,structured_payload,memory_key,'recent' FROM ranked
     WHERE (recent AND recent_rank<=$8) OR (overall=1 AND level=0 AND NOT COALESCE(has_recent,false))
), documents AS MATERIALIZED (
    SELECT d.id,$1::text AS tenant_id,$2::text AS source_id,'thread_summary' AS kind,
           false AS is_agent,d.lane,d.data,d.level,d.created_at AS document_at,
           0 AS subject_rank,d.payload_schema,d.structured_payload,
           NULL::text AS subject_id,NULL::text AS memory_key,
           engine_memory_output_withheld($1,$2,'thread_summary',d.id) AS withheld
      FROM thread_frontier d
    UNION ALL
    SELECT d.id,$1,$2,'subject_memory',d.lane='agent',d.lane,d.data,d.level,d.updated_at,
           array_position($6,d.subject_id),d.payload_schema,d.structured_payload,d.subject_id,d.memory_key,
           engine_memory_output_withheld($1,$2,'subject_memory',d.id)
      FROM subject_frontier d
), classified_documents AS (
    SELECT d.*,COALESCE(d.payload_schema,d.structured_payload->>'schema_version') AS schema
      FROM documents d
)
SELECT d.lane,
       CASE WHEN d.schema IS NULL AND NOT d.withheld THEN d.data
            ELSE (d.data - ARRAY['structured_payload','summary_text','text'])
                 || jsonb_build_object(CASE WHEN d.kind='thread_summary' THEN 'summary_text' ELSE 'text' END,''::text)
        END AS data,
       d.id,(NOT d.withheld OR (d.schema IS NOT NULL AND p.facts IS NOT NULL)) AS visible,
       d.schema AS payload_schema,
       CASE WHEN d.withheld OR d.is_agent OR d.structured_payload->>'current_goal' IS NULL THEN NULL
            WHEN EXISTS (
                SELECT 1 FROM engine_memory_fact_projections prior
                LEFT JOIN engine_memory_user_fact_controls c USING (tenant_id,source_id,fact_id)
                LEFT JOIN engine_memory_fact_expirations expiry USING (tenant_id,source_id,fact_id)
                WHERE (prior.tenant_id,prior.source_id,prior.output_kind,prior.output_id)=(d.tenant_id,d.source_id,d.kind,d.id)
                  AND (c.corrected_value IS NOT NULL OR prior.status='superseded' OR expiry.expires_at<=now()
                       OR engine_memory_fact_has_successor(prior.tenant_id,prior.source_id,prior.fact_id))
            ) THEN NULL
            ELSE d.structured_payload->>'current_goal'
       END AS current_goal,
       CASE WHEN d.withheld OR d.schema IS NOT NULL THEN NULL
            WHEN d.kind='thread_summary' THEN d.data->>'summary_text'
            ELSE format('[subject_id=%s][memory_type=%s][level=%s][memory_key=%s]%s%s',
                        d.subject_id,CASE WHEN d.is_agent THEN 'agent_memory' ELSE 'project_summary' END,
                        d.level,d.memory_key,chr(10),d.data->>'text')
       END AS archived_text,
       COALESCE(p.facts,'[]'::jsonb) AS facts
  FROM classified_documents d
  LEFT JOIN LATERAL (
    SELECT
           jsonb_agg(jsonb_build_object(
               'fact_id',fact.fact_id,'fact_key',fact.fact_key,
               'collection',split_part(fact.searchable_text,' ',1),'status',fact.status,
               'fact_value',COALESCE(to_jsonb(fact.corrected_value),fact.fact_value),
               'corrected',fact.corrected_value IS NOT NULL,'source_refs',fact.source_refs,
               'source_fact_refs',fact.source_fact_refs,
               'tool_execution',engine_memory_verified_tool_execution(fact.tenant_id,fact.source_id,fact.fact_id),
               'observed_at',fact.observed_at,'expires_at',fact.expires_at,'canonical_id',dream.canonical_id,
               'equivalent_ids',annotation.equivalent_ids,'conflicted',annotation.conflicted
           ) ORDER BY fact.fact_key,fact.fact_id) AS facts
      FROM (
          -- Bind the eligible-fact lookup to the authorized document.
          SELECT f.tenant_id,f.source_id,f.fact_id,f.fact_key,f.searchable_text,
                 f.status,f.fact_value,f.corrected_value,f.source_refs,f.source_fact_refs,f.observed_at,f.expires_at
            FROM engine_memory_dream_recall_facts f
           WHERE (f.tenant_id,f.source_id,f.output_kind,f.output_id)=(d.tenant_id,d.source_id,d.kind,d.id)
             AND NOT f.user_deprioritized
             AND (f.scope_kind<>'agent' OR f.user_pinned OR f.corrected_value IS NOT NULL
                  OR engine_memory_agent_experience_ready(f.tenant_id,f.source_id,f.fact_id))
             AND (d.payload_schema IS NOT NULL OR d.structured_payload IS NOT NULL)
           OFFSET 0
      ) fact
      LEFT JOIN engine_memory_dream_current_members dream USING (tenant_id,source_id,fact_id)
      CROSS JOIN LATERAL engine_memory_recall_annotation(fact.tenant_id,fact.source_id,fact.fact_id) annotation
  ) p ON true
 ORDER BY d.subject_rank,d.level DESC,d.document_at DESC,d.id DESC;
