-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

-- A confidence label is a claim made during generation. State changes also
-- require an eligible origin of the asserted role, through links and input
-- refs that actually contributed the same typed value.
CREATE FUNCTION engine_memory_dream_evidence_origins(tenant TEXT, source TEXT, fact TEXT)
RETURNS TEXT[] LANGUAGE sql STABLE AS $$
    WITH RECURSIVE proof(output_kind,output_id,fact_value,confidence,source_refs,depth) AS (
        SELECT f.output_kind,f.output_id,f.fact_value,f.confidence,f.source_refs,0
          FROM engine_memory_eligible_facts f
         WHERE (f.tenant_id,f.source_id,f.fact_id)=(tenant,source,fact)
           AND f.confidence IN ('explicit_user','tool_evidence')
        UNION
        SELECT f.output_kind,f.output_id,f.fact_value,f.confidence,f.source_refs,p.depth+1
          FROM proof p
          JOIN engine_memory_derivation_edges e ON (e.tenant_id,e.source_id,e.output_kind,e.output_id)=
                                                     (tenant,source,p.output_kind,p.output_id)
            AND e.status='active' AND p.source_refs ? e.input_id
          JOIN engine_memory_eligible_facts f ON (f.tenant_id,f.source_id,f.output_kind,f.output_id)=
                                                   (e.tenant_id,e.source_id,e.input_kind,e.input_id)
            AND f.fact_value=p.fact_value AND f.confidence=p.confidence
         WHERE p.depth<6
    )
    SELECT ARRAY(
        SELECT DISTINCT r.id FROM proof p
        JOIN engine_summary_record_coverage c
          ON (c.tenant_id,c.source_id,c.summary_id)=(tenant,source,p.output_id)
         AND c.status='active' AND p.source_refs ? c.record_id
        JOIN engine_records r ON (r.tenant_id,r.source_id,r.id)=(c.tenant_id,c.source_id,c.record_id)
          AND r.recall_eligible
        WHERE p.output_kind='thread_summary'
          AND ((p.confidence='explicit_user' AND r.role='user')
            OR (p.confidence='tool_evidence' AND r.role='tool'))
        ORDER BY r.id
    );
$$;
