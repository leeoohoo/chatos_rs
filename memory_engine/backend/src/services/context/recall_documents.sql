-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

-- Resolve the bounded document IDs before joining fact eligibility and annotations.
WITH requested AS MATERIALIZED (
    SELECT DISTINCT $1::text AS tenant_id,$2::text AS source_id,unnest($3::text[]) AS id
), documents AS (
    SELECT r.*,'thread_summary' AS kind,false AS is_agent,s.payload_schema,s.structured_payload,
           s.data->>'summary_text' AS archived_text,
           engine_memory_output_withheld(r.tenant_id,r.source_id,'thread_summary',r.id) AS withheld
      FROM requested r JOIN engine_summaries s USING (tenant_id,source_id,id)
     WHERE s.status='done' AND s.recall_eligible
    UNION ALL
    SELECT r.*,'subject_memory',m.memory_type='agent_memory',m.payload_schema,m.structured_payload,
           format('[subject_id=%s][memory_type=%s][level=%s][memory_key=%s]%s%s',
                  m.subject_id,m.memory_type,m.level,m.memory_key,chr(10),m.data->>'text'),
           engine_memory_output_withheld(r.tenant_id,r.source_id,'subject_memory',r.id)
      FROM requested r JOIN engine_subject_memories m USING (tenant_id,source_id,id)
     WHERE m.status='active' AND m.recall_eligible
), eligible AS MATERIALIZED (
    SELECT f.tenant_id,f.source_id,f.output_kind,f.output_id,f.fact_id,f.fact_key,f.searchable_text,
           f.status,f.fact_value,f.corrected_value,f.source_refs,f.observed_at
      FROM documents d JOIN engine_memory_dream_recall_facts f
      ON (f.tenant_id,f.source_id,f.output_kind,f.output_id)=(d.tenant_id,d.source_id,d.kind,d.id)
     WHERE NOT f.user_deprioritized
       AND (f.scope_kind<>'agent' OR f.user_pinned OR f.corrected_value IS NOT NULL
            OR engine_memory_agent_experience_ready(f.tenant_id,f.source_id,f.fact_id))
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
      FROM eligible fact
      LEFT JOIN engine_memory_dream_current_members dream USING (tenant_id,source_id,fact_id)
      CROSS JOIN LATERAL engine_memory_recall_annotation(fact.tenant_id,fact.source_id,fact.fact_id) annotation
     GROUP BY fact.output_kind,fact.output_id
)
SELECT d.id,COALESCE(d.payload_schema,d.structured_payload->>'schema_version') AS payload_schema,
       CASE WHEN d.withheld OR d.is_agent OR d.structured_payload->>'current_goal' IS NULL THEN NULL
            WHEN EXISTS (
                SELECT 1 FROM engine_memory_fact_projections prior
                LEFT JOIN engine_memory_user_fact_controls c USING (tenant_id,source_id,fact_id)
                WHERE (prior.tenant_id,prior.source_id,prior.output_kind,prior.output_id)=(d.tenant_id,d.source_id,d.kind,d.id)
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
