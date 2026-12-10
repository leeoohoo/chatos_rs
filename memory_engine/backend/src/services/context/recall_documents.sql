-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

WITH documents AS (
    SELECT id,'thread_summary' AS kind,false AS is_agent,payload_schema,structured_payload,
           data->>'summary_text' AS archived_text,
           engine_memory_output_withheld(tenant_id,source_id,'thread_summary',id) AS withheld
      FROM engine_summaries
     WHERE tenant_id=$1 AND source_id=$2 AND id=ANY($3) AND status='done' AND recall_eligible
    UNION ALL
    SELECT id,'subject_memory',memory_type='agent_memory',payload_schema,structured_payload,
           format('[subject_id=%s][memory_type=%s][level=%s][memory_key=%s]%s%s',
                  subject_id,memory_type,level,memory_key,chr(10),data->>'text'),
           engine_memory_output_withheld(tenant_id,source_id,'subject_memory',id)
      FROM engine_subject_memories
     WHERE tenant_id=$1 AND source_id=$2 AND id=ANY($3) AND status='active' AND recall_eligible
), projected AS (
    SELECT fact.output_kind,fact.output_id,
           jsonb_agg(jsonb_build_object(
               'fact_id',fact.fact_id,'fact_key',fact.fact_key,
               'collection',split_part(fact.searchable_text,' ',1),'status',fact.status,
               'fact_value',COALESCE(to_jsonb(fact.corrected_value),fact.fact_value),
               'corrected',fact.corrected_value IS NOT NULL,'source_refs',fact.source_refs,
               'observed_at',fact.observed_at,'canonical_id',dream.canonical_id,
               'equivalent_ids',annotation.equivalent_ids,'conflicted',annotation.conflicted
           ) ORDER BY fact.fact_key,fact.fact_id) AS facts
      FROM engine_memory_dream_recall_facts fact
      LEFT JOIN engine_memory_dream_current_members dream USING (tenant_id,source_id,fact_id)
      CROSS JOIN LATERAL engine_memory_recall_annotation(fact.tenant_id,fact.source_id,fact.fact_id) annotation
     WHERE fact.tenant_id=$1 AND fact.source_id=$2 AND fact.output_id=ANY($3)
       AND NOT fact.user_deprioritized
       AND (fact.scope_kind<>'agent' OR fact.user_pinned OR fact.corrected_value IS NOT NULL
            OR engine_memory_agent_experience_ready(fact.tenant_id,fact.source_id,fact.fact_id))
     GROUP BY fact.output_kind,fact.output_id
)
SELECT d.id,COALESCE(d.payload_schema,d.structured_payload->>'schema_version') AS payload_schema,
       CASE WHEN d.withheld OR d.is_agent OR d.structured_payload->>'current_goal' IS NULL THEN NULL
            WHEN EXISTS (
                SELECT 1 FROM engine_memory_fact_projections prior
                LEFT JOIN engine_memory_user_fact_controls c USING (tenant_id,source_id,fact_id)
                WHERE (prior.tenant_id,prior.source_id,prior.output_kind,prior.output_id)=($1,$2,d.kind,d.id)
                  AND (c.corrected_value IS NOT NULL OR prior.status='superseded'
                       OR engine_memory_fact_has_successor(prior.tenant_id,prior.source_id,prior.fact_id))
            ) THEN NULL
            ELSE d.structured_payload->>'current_goal'
       END AS current_goal,
       CASE WHEN NOT d.withheld THEN d.archived_text END AS archived_text,COALESCE(p.facts,'[]'::jsonb) AS facts
  FROM documents d
  LEFT JOIN projected p ON (p.output_kind,p.output_id)=(d.kind,d.id)
    AND (d.payload_schema IS NOT NULL OR d.structured_payload IS NOT NULL)
 WHERE NOT d.withheld OR (COALESCE(d.payload_schema,d.structured_payload->>'schema_version') IS NOT NULL AND p.facts IS NOT NULL);
