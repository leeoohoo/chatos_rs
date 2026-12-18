-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

-- Compare completed observations in different summaries within one thread and
-- project partition. Retain only facts whose full cited record set resolves to
-- an eligible tool invocation. Output aggregate coverage and no memory text.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL statement_timeout='6s';
SET LOCAL lock_timeout='1200ms';
SET LOCAL jit=off;
WITH summaries AS MATERIALIZED (
    SELECT tenant_id,source_id,id,thread_id,project_partition_key,structured_payload
      FROM engine_summaries
     WHERE level=0 AND status='done' AND recall_eligible
       AND jsonb_typeof(structured_payload->'completed')='array'
     ORDER BY created_at DESC,tenant_id,source_id,id LIMIT 3000
), claims AS MATERIALIZED (
    SELECT s.tenant_id,s.source_id,s.thread_id,s.project_partition_key,s.id,
           f.value->>'fact_key' AS fact_key, f.value->>'value' AS claim,
           f.value->'source_refs' AS refs
      FROM summaries s
      CROSS JOIN LATERAL jsonb_array_elements(s.structured_payload->'completed') f
     WHERE f.value->>'status'='active' AND f.value->>'confidence'='tool_evidence'
       AND jsonb_typeof(f.value->'value')='string'
       AND jsonb_typeof(f.value->'source_refs')='array'
       AND NULLIF(f.value->>'fact_key','') IS NOT NULL
       AND char_length(f.value->>'value') BETWEEN 4 AND 1200
), grounded AS MATERIALIZED (
    SELECT f.*,t.call_id,t.first_at,t.last_at
      FROM claims f
      CROSS JOIN LATERAL (
        SELECT min(r.created_at) AS first_at,max(r.created_at) AS last_at,
               min(call.id) AS call_id,count(DISTINCT r.id) AS records,count(DISTINCT call.id) AS calls,
               count(*) FILTER (WHERE call.id IS NULL) AS unknown_records
          FROM jsonb_array_elements_text(f.refs) ref(id)
          JOIN engine_summary_record_coverage c
            ON (c.tenant_id,c.source_id,c.summary_id,c.record_id)=(f.tenant_id,f.source_id,f.id,ref.id)
           AND c.status='active'
          CROSS JOIN LATERAL (
             SELECT id,created_at,data FROM engine_records
              WHERE (tenant_id,source_id,id)=(c.tenant_id,c.source_id,c.record_id)
                AND role='tool' AND recall_eligible LIMIT 1
          ) r
          CROSS JOIN LATERAL (SELECT NULLIF(btrim(r.data #>> '{metadata,tool_call_id}'),'') AS id) call
      ) t
     WHERE jsonb_array_length(f.refs) BETWEEN 1 AND 8
       AND t.records=jsonb_array_length(f.refs) AND t.calls=1 AND t.unknown_records=0
), compared AS MATERIALIZED (
    SELECT a.call_id=b.call_id AS same_call,a.claim=b.claim AS same_text,
           (a.last_at<b.first_at OR b.last_at<a.first_at) AS nonoverlap,
           similarity(a.claim,b.claim)>=0.27 AS similar_text
      FROM grounded a JOIN grounded b USING (tenant_id,source_id,thread_id,project_partition_key,fact_key)
     WHERE a.id<b.id
)
SELECT jsonb_build_object(
 'read_only',current_setting('transaction_read_only'),
 'snapshot_at',transaction_timestamp(),
 'summaries',(SELECT count(*) FROM summaries),
 'tool_evidence_claims',(SELECT count(*) FROM claims),
 'grounded_tool_observations',(SELECT count(*) FROM grounded),
 'same_call_different_wording_candidates',count(*) FILTER (WHERE same_call AND NOT same_text AND similar_text),
 'distinct_tool_events',count(*) FILTER (WHERE NOT same_call AND nonoverlap AND similar_text),
 'identical_claim_different_event',count(*) FILTER (WHERE NOT same_call AND nonoverlap AND same_text))
FROM compared;
ROLLBACK;
