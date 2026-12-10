-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

-- Evidence-based reference for cross-layer copies and repeated tool events.
-- Return opaque case numbers and proof types only. Fact text and IDs stay in
-- PostgreSQL. This audit measures the legacy production data.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL statement_timeout='6s';
SET LOCAL lock_timeout='1200ms';
SET LOCAL jit=off;
SET LOCAL enable_nestloop=off;

WITH lineage AS MATERIALIZED (
    SELECT e.tenant_id,e.source_id,e.id AS edge_id,e.input_id,e.output_id,
           s.structured_payload AS summary_payload,m.structured_payload AS project_payload
      FROM engine_memory_derivation_edges e
      JOIN engine_summaries s ON (s.tenant_id,s.source_id,s.id)=(e.tenant_id,e.source_id,e.input_id)
      JOIN engine_subject_memories m ON (m.tenant_id,m.source_id,m.id)=(e.tenant_id,e.source_id,e.output_id)
       AND m.project_partition_key=s.project_partition_key
     WHERE e.status='active' AND e.derivation_kind='project_memory'
       AND e.input_kind='thread_summary' AND e.output_kind='subject_memory'
       AND s.level=0 AND s.status='done' AND s.recall_eligible
       AND m.status='active' AND m.recall_eligible
       AND s.structured_payload IS NOT NULL AND m.structured_payload IS NOT NULL
     ORDER BY e.created_at DESC,e.tenant_id,e.source_id,e.id
     LIMIT 1000
), observations AS MATERIALIZED (
    SELECT l.tenant_id,l.source_id,l.edge_id,l.input_id,l.output_id,payload.is_summary,
           category.key AS category,fact.value->>'fact_id' AS fact_id,
           fact.value->>'fact_key' AS fact_key,fact.value->>'value' AS fact_text,
           fact.value->>'confidence' AS confidence,
           fact.value->>'observed_at' AS observed_at_input,
           CASE WHEN pg_input_is_valid(fact.value->>'observed_at','timestamp with time zone')
                THEN (fact.value->>'observed_at')::timestamptz END AS observed_at,
           CASE WHEN jsonb_typeof(fact.value->'source_refs')='array'
                THEN fact.value->'source_refs' ELSE '[]'::jsonb END AS refs
      FROM lineage l
      CROSS JOIN LATERAL (VALUES (true,l.summary_payload),(false,l.project_payload)) payload(is_summary,body)
      CROSS JOIN LATERAL jsonb_each(
          CASE WHEN jsonb_typeof(payload.body)='object' THEN payload.body ELSE '{}'::jsonb END
      ) category
      CROSS JOIN LATERAL jsonb_array_elements(
          CASE WHEN jsonb_typeof(category.value)='array' THEN category.value ELSE '[]'::jsonb END
      ) fact
     WHERE category.key IN ('completed','decisions','open_items','blockers','artifacts',
                            'constraints','stable_preferences','uncertainties')
       AND fact.value->>'status'='active' AND jsonb_typeof(fact.value->'value')='string'
), source_facts AS MATERIALIZED (
    SELECT f.*,proof.record_count,proof.tool_count,proof.tool_ids
      FROM observations f
      CROSS JOIN LATERAL (
          SELECT count(DISTINCT r.id) AS record_count,
                 count(DISTINCT r.id) FILTER (WHERE tool.call_id IS NOT NULL) AS tool_count,
                 array_agg(DISTINCT tool.call_id) FILTER (WHERE tool.call_id IS NOT NULL) AS tool_ids
            FROM jsonb_array_elements_text(f.refs) cited(record_id)
            JOIN engine_summary_record_coverage coverage
              ON (coverage.tenant_id,coverage.source_id,coverage.summary_id,coverage.record_id)=
                 (f.tenant_id,f.source_id,f.input_id,cited.record_id) AND coverage.status='active'
            CROSS JOIN LATERAL (
                SELECT r.id,r.role,r.data FROM engine_records r
                 WHERE (r.tenant_id,r.source_id,r.id)=(coverage.tenant_id,coverage.source_id,coverage.record_id)
                   AND r.recall_eligible
                 LIMIT 1
            ) r
            CROSS JOIN LATERAL (SELECT CASE WHEN r.role='tool'
                THEN NULLIF(btrim(r.data #>> '{metadata,tool_call_id}'),'') END AS call_id) tool
      ) proof
     WHERE f.is_summary
), project_facts AS (
    SELECT * FROM observations WHERE NOT is_summary AND refs ? input_id
), reference_parent AS MATERIALIZED (
    SELECT b.tenant_id,b.source_id,b.edge_id,b.fact_id AS project_fact_id,
           count(a.fact_id) AS matching_occurrences,min(a.fact_id) AS source_fact_id
      FROM project_facts b
      LEFT JOIN source_facts a USING (tenant_id,source_id,edge_id)
     WHERE b.refs=jsonb_build_array(b.input_id)
       AND (b.observed_at_input IS NULL OR b.observed_at IS NOT NULL)
       AND (a.observed_at_input IS NULL OR a.observed_at IS NOT NULL)
       AND (b.observed_at IS NULL OR a.observed_at IS NULL OR a.observed_at=b.observed_at)
       AND (a.fact_key=b.fact_key OR (a.fact_text=b.fact_text AND a.category=b.category))
     GROUP BY b.tenant_id,b.source_id,b.edge_id,b.fact_id
), pairs AS MATERIALIZED (
    SELECT a.tenant_id,a.source_id,a.edge_id,a.fact_id AS source_fact_id,b.fact_id AS project_fact_id,
           CASE WHEN target.record_count=jsonb_array_length(target.refs) AND target.record_count>0
                      AND target.fact_key=b.fact_key AND target.category=b.category AND target.fact_text=b.fact_text
                THEN CASE WHEN a.fact_id=target.fact_id THEN 'equivalent'
                          WHEN a.category='completed' AND a.confidence='tool_evidence'
                               AND target.confidence='tool_evidence'
                               AND a.fact_key=target.fact_key AND a.fact_text=target.fact_text
                               AND a.observed_at IS NOT NULL AND target.observed_at=b.observed_at
                               AND a.observed_at<>target.observed_at
                               AND a.record_count=jsonb_array_length(a.refs)
                               AND a.record_count=a.tool_count AND target.record_count=target.tool_count
                               AND cardinality(a.tool_ids)=1 AND cardinality(target.tool_ids)=1
                               AND NOT (a.tool_ids && target.tool_ids)
                          THEN 'distinct'
                     END
           END AS reference_relation
      FROM project_facts b
      JOIN source_facts a USING (tenant_id,source_id,edge_id)
      LEFT JOIN reference_parent p ON (p.tenant_id,p.source_id,p.edge_id,p.project_fact_id)=
                                      (b.tenant_id,b.source_id,b.edge_id,b.fact_id)
                                  AND p.matching_occurrences=1
      LEFT JOIN source_facts target ON (target.tenant_id,target.source_id,target.edge_id,target.fact_id)=
                                       (p.tenant_id,p.source_id,p.edge_id,p.source_fact_id)
     WHERE char_length(a.fact_text) BETWEEN 4 AND 1200
       AND char_length(b.fact_text) BETWEEN 4 AND 1200
       AND (a.fact_key=b.fact_key OR similarity(a.fact_text,b.fact_text)>=0.27
            OR (jsonb_array_length(b.refs)=1 AND a.category=b.category))
), paraphrase_candidates AS (
    SELECT a.fact_text AS summary_text,b.fact_text AS project_text,
           a.observed_at=b.observed_at AS exact_observation_time,
           a.record_count=a.tool_count AND cardinality(a.tool_ids)=1 AS single_tool_call
      FROM project_facts b
      JOIN reference_parent p ON (p.tenant_id,p.source_id,p.edge_id,p.project_fact_id)=
                                 (b.tenant_id,b.source_id,b.edge_id,b.fact_id)
                               AND p.matching_occurrences=1
      JOIN source_facts a ON (a.tenant_id,a.source_id,a.edge_id,a.fact_id)=
                             (p.tenant_id,p.source_id,p.edge_id,p.source_fact_id)
     WHERE a.fact_key=b.fact_key AND a.category=b.category AND a.fact_text<>b.fact_text
       AND a.record_count=jsonb_array_length(a.refs) AND a.record_count>0
       AND char_length(a.fact_text) BETWEEN 4 AND 1200
       AND char_length(b.fact_text) BETWEEN 4 AND 1200
), reference_cases AS (
    SELECT 'source-case-'||row_number() OVER (ORDER BY tenant_id,source_id,edge_id,source_fact_id,project_fact_id) AS case_id,
           reference_relation,
           CASE reference_relation WHEN 'equivalent' THEN 'single_covered_occurrence'
                                   WHEN 'distinct' THEN 'separate_tool_calls' END AS proof
      FROM pairs
     WHERE reference_relation IS NOT NULL
)
SELECT jsonb_build_object(
    'schema','dream-reference-audit-v1',
    'snapshot_at',transaction_timestamp(),
    'read_only',current_setting('transaction_read_only'),
    'audit_edges',(SELECT count(*) FROM lineage),
    'candidate_pairs',(SELECT count(*) FROM pairs),
    'equivalent',(SELECT count(*) FROM reference_cases WHERE reference_relation='equivalent'),
    'distinct',(SELECT count(*) FROM reference_cases WHERE reference_relation='distinct'),
    'unresolved',(SELECT count(*) FROM pairs WHERE reference_relation IS NULL),
    'paraphrase_candidates',(SELECT jsonb_build_object(
        'different_wording',count(*),
        'similar_wording',count(*) FILTER (WHERE similarity(summary_text,project_text)>=0.27),
        'exact_observation_time',count(*) FILTER (WHERE exact_observation_time),
        'single_tool_call',count(*) FILTER (WHERE single_tool_call)
    ) FROM paraphrase_candidates),
    'reference_cases',COALESCE((SELECT jsonb_agg(to_jsonb(c) ORDER BY case_id) FROM reference_cases c),'[]'::jsonb)
);
ROLLBACK;
