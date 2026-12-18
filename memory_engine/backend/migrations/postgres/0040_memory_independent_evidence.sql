-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

-- A document can mix withdrawn and independent observations. Its prose is
-- withheld as a unit, while a typed fact remains readable if all of its own
-- cited inputs can still be resolved to eligible evidence.
CREATE FUNCTION engine_memory_fact_evidence_visible(
    tenant TEXT, source TEXT, kind TEXT, id TEXT, refs JSONB
) RETURNS BOOLEAN LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN NOT engine_memory_output_withheld($1,$2,$3,$4) THEN true
        ELSE jsonb_array_length($5)>0 AND NOT EXISTS (
            SELECT 1 FROM jsonb_array_elements_text($5) AS ref(value)
             WHERE NOT EXISTS (
                 SELECT 1 FROM engine_summary_record_coverage c
                 JOIN engine_memory_input_records r
                      ON (r.tenant_id,r.source_id,r.id)=(c.tenant_id,c.source_id,c.record_id)
                 WHERE $3='thread_summary' AND (c.tenant_id,c.source_id,c.summary_id,c.record_id)=
                       ($1,$2,$4,ref.value) AND c.status='active'
             ) AND NOT EXISTS (
                 SELECT 1 FROM engine_memory_derivation_edges e
                  WHERE (e.tenant_id,e.source_id,e.output_kind,e.output_id,e.input_id)=
                        ($1,$2,$3,$4,ref.value) AND e.status='active'
                    AND NOT engine_memory_output_withheld($1,$2,e.input_kind,e.input_id)
                    AND ((e.input_kind='thread_summary' AND EXISTS (
                        SELECT 1 FROM engine_summaries s WHERE (s.tenant_id,s.source_id,s.id)=
                            ($1,$2,e.input_id) AND s.status='done' AND s.recall_eligible
                    )) OR (e.input_kind='subject_memory' AND EXISTS (
                        SELECT 1 FROM engine_subject_memories m WHERE (m.tenant_id,m.source_id,m.id)=
                            ($1,$2,e.input_id) AND m.status='active' AND m.recall_eligible
                    )))
             )
        ) END;
$$;

CREATE OR REPLACE VIEW engine_memory_eligible_facts AS
    SELECT f.*
      FROM engine_memory_fact_projections f
     WHERE engine_memory_fact_evidence_visible(f.tenant_id,f.source_id,f.output_kind,f.output_id,f.source_refs)
       AND ((f.output_kind='thread_summary' AND EXISTS (
                SELECT 1 FROM engine_summaries s
                 WHERE (s.tenant_id,s.source_id,s.id)=(f.tenant_id,f.source_id,f.output_id)
                   AND s.status='done' AND s.recall_eligible))
        OR (f.output_kind='subject_memory' AND EXISTS (
                SELECT 1 FROM engine_subject_memories m
                 WHERE (m.tenant_id,m.source_id,m.id)=(f.tenant_id,f.source_id,f.output_id)
                   AND m.status='active' AND m.recall_eligible)));

CREATE OR REPLACE VIEW engine_memory_dream_recall_facts AS
    SELECT f.* FROM engine_memory_eligible_facts f
     WHERE (f.status IN ('active','uncertain')
            OR (f.status='superseded' AND EXISTS (
                SELECT 1 FROM engine_memory_user_fact_controls c
                 WHERE (c.tenant_id,c.source_id,c.fact_id)=(f.tenant_id,f.source_id,f.fact_id)
                   AND c.corrected_value IS NOT NULL
            )))
       AND NOT EXISTS (
           SELECT 1 FROM engine_memory_user_fact_controls c
            WHERE (c.tenant_id,c.source_id,c.fact_id)=(f.tenant_id,f.source_id,f.fact_id) AND c.forgotten
       )
       AND (
           EXISTS (SELECT 1 FROM engine_memory_user_fact_controls c
            WHERE (c.tenant_id,c.source_id,c.fact_id)=(f.tenant_id,f.source_id,f.fact_id) AND c.corrected_value IS NOT NULL)
           OR NOT EXISTS (
               SELECT 1 FROM engine_memory_recall_relations r
                WHERE (r.tenant_id,r.source_id,r.from_fact_id)=(f.tenant_id,f.source_id,f.fact_id)
                  AND r.relation='state_change'
           )
       );
