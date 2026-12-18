-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

-- This audit emits counts only and reads the legacy structured payloads.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL statement_timeout='6s';
SET LOCAL lock_timeout='1200ms';
WITH sample AS MATERIALIZED (
 SELECT e.tenant_id,e.source_id,e.input_id,e.output_id,s.structured_payload AS summary,m.structured_payload AS memory
   FROM engine_memory_derivation_edges e
   JOIN engine_summaries s ON (s.tenant_id,s.source_id,s.id)=(e.tenant_id,e.source_id,e.input_id)
   JOIN engine_subject_memories m ON (m.tenant_id,m.source_id,m.id)=(e.tenant_id,e.source_id,e.output_id)
     AND m.project_partition_key=s.project_partition_key
  WHERE e.status='active' AND e.derivation_kind='project_memory'
    AND e.input_kind='thread_summary' AND e.output_kind='subject_memory'
    AND s.recall_eligible AND s.status='done' AND m.recall_eligible AND m.status='active'
    AND s.structured_payload IS NOT NULL AND m.structured_payload IS NOT NULL
  ORDER BY e.created_at DESC,e.id LIMIT 40
), sampled_facts AS MATERIALIZED (
 SELECT s.tenant_id,s.source_id,s.input_id,s.output_id,d.side,f.key AS collection,x.value
   FROM sample s
   CROSS JOIN LATERAL (VALUES ('summary',s.summary),('memory',s.memory)) d(side,payload)
   CROSS JOIN LATERAL jsonb_each(d.payload) f
   CROSS JOIN LATERAL jsonb_array_elements(CASE WHEN jsonb_typeof(f.value)='array' THEN f.value ELSE '[]'::jsonb END) x
  WHERE f.key IN ('completed','decisions','open_items','blockers','artifacts','constraints','stable_preferences','uncertainties')
    AND x.value->>'status'='active' AND jsonb_typeof(x.value->'value')='string'
), pairs AS MATERIALIZED (
 SELECT a.tenant_id,a.source_id,a.input_id,a.output_id,a.value->>'fact_id' a_id,b.value->>'fact_id' b_id,
        b.value->'source_refs' ? a.input_id AS cites,
        (a.collection=b.collection AND a.value->>'fact_key'=b.value->>'fact_key'
          AND a.value->'value'=b.value->'value'
          AND (a.value->>'observed_at' IS NULL OR b.value->>'observed_at' IS NULL
               OR a.value->>'observed_at'=b.value->>'observed_at')
          AND b.value->'source_refs'=jsonb_build_array(a.input_id)) AS strict,
        similarity(a.value->>'value',b.value->>'value') AS score
 FROM sampled_facts a JOIN sampled_facts b USING (tenant_id,source_id,input_id,output_id)
 WHERE a.side='summary' AND b.side='memory'
)
SELECT jsonb_build_object('read_only',current_setting('transaction_read_only'),
 'sample_edges',(SELECT count(*) FROM sample),'string_facts',(SELECT count(*) FROM sampled_facts),
 'cited_high_similarity_pairs',count(*) FILTER (WHERE cites AND score>=0.65),
 'strict_equivalent_pairs',count(*) FILTER (WHERE strict),
 'outputs_with_strict_equivalence',count(DISTINCT (tenant_id,source_id,output_id)) FILTER (WHERE strict))
 FROM pairs;
ROLLBACK;
