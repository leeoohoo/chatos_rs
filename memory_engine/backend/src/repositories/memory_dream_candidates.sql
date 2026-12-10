-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

WITH scope AS (
    SELECT scope_kind,scope_key,project_partition_key
      FROM engine_memory_dream_scopes WHERE tenant_id=$1 AND source_id=$2 AND scope_id=$3
), members AS MATERIALIZED (
    SELECT f.fact_id,f.output_id,f.fact_key,f.source_refs,f.source_fact_refs,f.observed_at,f.confidence,expiry.expires_at,
           split_part(f.searchable_text,' ',1) AS collection,
           f.fact_value#>>'{}' AS value,member.canonical_id,
           row_number() OVER (PARTITION BY f.fact_key
              ORDER BY f.observed_at NULLS LAST,f.created_at,f.fact_id) AS key_position
      FROM engine_memory_dream_members member
      JOIN engine_memory_eligible_facts f USING(tenant_id,source_id,fact_id)
      LEFT JOIN engine_memory_fact_expirations expiry USING(tenant_id,source_id,fact_id)
     WHERE member.tenant_id=$1 AND member.source_id=$2 AND member.scope_id=$3 AND member.input_revision=$4
       AND f.status='active' AND (expiry.expires_at IS NULL OR expiry.expires_at>now())
       AND jsonb_typeof(f.fact_value)='string'
       AND char_length(f.fact_value#>>'{}') BETWEEN 4 AND 1200
       AND NOT EXISTS (SELECT 1 FROM engine_memory_user_fact_controls c
                        WHERE (c.tenant_id,c.source_id,c.fact_id)=(f.tenant_id,f.source_id,f.fact_id)
                          AND (c.forgotten OR c.corrected_value IS NOT NULL))
), proposal_pairs AS (
    SELECT a.fact_id AS left_id,b.fact_id AS right_id,false AS cross_layer,
           CASE WHEN a.fact_key=b.fact_key THEN 1.1 ELSE similarity(a.value,b.value) END AS score,
           a.output_id AS left_output,b.output_id AS right_output,
           a.fact_key AS left_key,b.fact_key AS right_key,a.collection AS left_collection,b.collection AS right_collection,
           a.value AS left_value,b.value AS right_value,a.confidence AS left_confidence,b.confidence AS right_confidence,
           a.observed_at AS left_time,b.observed_at AS right_time,a.source_refs AS left_refs,b.source_refs AS right_refs,
           a.expires_at AS left_expiry,b.expires_at AS right_expiry,
           a.source_fact_refs AS left_fact_refs,b.source_fact_refs AS right_fact_refs,
           NULL::text AS source_fact,NULL::text AS derived_fact
      FROM members a JOIN members b ON a.fact_id<b.fact_id
        AND a.canonical_id<>b.canonical_id
        AND (
            (a.fact_key=b.fact_key AND abs(a.key_position-b.key_position)<=4 AND a.value<>b.value)
            OR (a.collection=b.collection AND a.source_refs ?| ARRAY(
                 SELECT DISTINCT value FROM jsonb_array_elements_text(b.source_refs)
               ) AND ((a.source_refs @> b.source_refs AND b.source_refs @> a.source_refs)
                       OR similarity(a.value,b.value)>=0.3))
        )
    UNION ALL
    SELECT LEAST(a.fact_id,b.fact_id),GREATEST(a.fact_id,b.fact_id),true,
           CASE WHEN a.fact_key=b.fact_key THEN 1.0 ELSE similarity(a.value,b.fact_value#>>'{}') END,
           CASE WHEN a.fact_id<b.fact_id THEN a.output_id ELSE b.output_id END,
           CASE WHEN a.fact_id<b.fact_id THEN b.output_id ELSE a.output_id END,
           CASE WHEN a.fact_id<b.fact_id THEN a.fact_key ELSE b.fact_key END,
           CASE WHEN a.fact_id<b.fact_id THEN b.fact_key ELSE a.fact_key END,
           CASE WHEN a.fact_id<b.fact_id THEN a.collection ELSE split_part(b.searchable_text,' ',1) END,
           CASE WHEN a.fact_id<b.fact_id THEN split_part(b.searchable_text,' ',1) ELSE a.collection END,
           CASE WHEN a.fact_id<b.fact_id THEN a.value ELSE b.fact_value#>>'{}' END,
           CASE WHEN a.fact_id<b.fact_id THEN b.fact_value#>>'{}' ELSE a.value END,
           CASE WHEN a.fact_id<b.fact_id THEN a.confidence ELSE b.confidence END,
           CASE WHEN a.fact_id<b.fact_id THEN b.confidence ELSE a.confidence END,
           CASE WHEN a.fact_id<b.fact_id THEN a.observed_at ELSE b.observed_at END,
           CASE WHEN a.fact_id<b.fact_id THEN b.observed_at ELSE a.observed_at END,
           CASE WHEN a.fact_id<b.fact_id THEN a.source_refs ELSE b.source_refs END,
           CASE WHEN a.fact_id<b.fact_id THEN b.source_refs ELSE a.source_refs END,
           CASE WHEN a.fact_id<b.fact_id THEN a.expires_at ELSE expiry.expires_at END,
           CASE WHEN a.fact_id<b.fact_id THEN expiry.expires_at ELSE a.expires_at END,
           CASE WHEN a.fact_id<b.fact_id THEN a.source_fact_refs ELSE b.source_fact_refs END,
           CASE WHEN a.fact_id<b.fact_id THEN b.source_fact_refs ELSE a.source_fact_refs END,
           b.fact_id,a.fact_id
      FROM scope s CROSS JOIN members a
      JOIN engine_memory_derivation_edges e ON e.tenant_id=$1 AND e.source_id=$2
        AND e.output_id=a.output_id AND e.status='active' AND e.derivation_kind='project_memory'
        AND e.output_kind='subject_memory' AND e.input_kind='thread_summary' AND a.source_refs ? e.input_id
      JOIN engine_memory_eligible_facts b ON b.tenant_id=e.tenant_id AND b.source_id=e.source_id
        AND b.output_id=e.input_id AND b.output_kind='thread_summary' AND b.status='active'
        AND b.scope_kind='thread' AND b.project_partition_key=s.project_partition_key
        AND jsonb_typeof(b.fact_value)='string' AND char_length(b.fact_value#>>'{}') BETWEEN 4 AND 1200
      LEFT JOIN engine_memory_fact_expirations expiry
        ON (expiry.tenant_id,expiry.source_id,expiry.fact_id)=(b.tenant_id,b.source_id,b.fact_id)
     WHERE s.scope_kind='project' AND a.fact_id<>b.fact_id
       AND (expiry.expires_at IS NULL OR expiry.expires_at>now())
       AND NOT EXISTS (SELECT 1 FROM engine_memory_user_fact_controls c
                        WHERE (c.tenant_id,c.source_id,c.fact_id)=(b.tenant_id,b.source_id,b.fact_id)
                          AND (c.forgotten OR c.corrected_value IS NOT NULL))
       AND (a.fact_key=b.fact_key OR similarity(a.value,b.fact_value#>>'{}')>=0.27
            OR (jsonb_array_length(a.source_refs)=1 AND a.collection=split_part(b.searchable_text,' ',1)))
)
SELECT jsonb_build_object('id',p.left_id,'output_id',p.left_output,'key',p.left_key,
                          'collection',p.left_collection,'text',p.left_value,'confidence',p.left_confidence,
                          'at',p.left_time,'refs',p.left_refs,'source_fact_refs',p.left_fact_refs,'expires_at',p.left_expiry,
                          'origin_refs',engine_memory_dream_evidence_origins($1,$2,p.left_id)),
       jsonb_build_object('id',p.right_id,'output_id',p.right_output,'key',p.right_key,
                          'collection',p.right_collection,'text',p.right_value,'confidence',p.right_confidence,
                          'at',p.right_time,'refs',p.right_refs,'source_fact_refs',p.right_fact_refs,'expires_at',p.right_expiry,
                          'origin_refs',engine_memory_dream_evidence_origins($1,$2,p.right_id)),
       p.cross_layer,
       CASE WHEN p.cross_layer THEN engine_memory_cross_layer_occurrence_link($1,$2,p.source_fact,p.derived_fact) END
  FROM proposal_pairs p
 WHERE NOT EXISTS (
       SELECT 1 FROM engine_memory_dream_relations known
        WHERE (known.tenant_id,known.source_id,known.scope_id,known.left_fact_id,known.right_fact_id)
              =($1,$2,$3,p.left_id,p.right_id)
          AND known.withdrawn_at IS NULL
          AND (known.basis='operator' OR split_part(known.policy_revision,':',1)=$5)
 )
 ORDER BY p.score DESC,GREATEST(p.left_time,p.right_time) DESC NULLS LAST,p.left_id,p.right_id
 LIMIT 12;
