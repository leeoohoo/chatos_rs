-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

-- A citation to a whole input output is not a citation to every record in it.
-- Narrow it only when there is one structurally resolvable, equivalent fact.
CREATE FUNCTION engine_memory_fact_input(
    tenant TEXT, source TEXT, derived_fact TEXT, input_kind TEXT, input_id TEXT
) RETURNS TEXT LANGUAGE sql STABLE AS $$
    WITH matches AS (
    SELECT parent.output_kind,parent.fact_id,parent.source_refs,count(*) OVER () AS matching_count
      FROM engine_memory_fact_projections child
      JOIN engine_memory_fact_projections parent USING (tenant_id,source_id)
     WHERE (child.tenant_id,child.source_id,child.fact_id)=($1,$2,$3)
       AND (parent.output_kind,parent.output_id)=($4,$5)
       AND parent.status<>'retired'
       AND (
           (parent.fact_key=child.fact_key AND parent.fact_value=child.fact_value
            AND split_part(parent.searchable_text,' ',1)=split_part(child.searchable_text,' ',1)
            AND (parent.observed_at IS NULL OR child.observed_at IS NULL OR parent.observed_at=child.observed_at))
           OR EXISTS (
               SELECT 1 FROM engine_memory_dream_effective_decisions r
                 JOIN engine_memory_dream_scopes s USING (tenant_id,source_id,scope_id)
                WHERE (r.tenant_id,r.source_id,r.left_fact_id,r.right_fact_id)=
                      ($1,$2,LEAST(parent.fact_id,child.fact_id),GREATEST(parent.fact_id,child.fact_id))
                  AND r.basis='operator' AND r.relation='equivalent' AND s.published_revision IS NOT NULL
           )
       )
    )
    SELECT parent.fact_id FROM matches parent
     WHERE parent.matching_count=1 AND jsonb_array_length(parent.source_refs)>0
       AND NOT EXISTS (
           SELECT 1 FROM jsonb_array_elements_text(parent.source_refs) ref(id)
            WHERE NOT EXISTS (
                SELECT 1 FROM engine_summary_record_coverage c
                 WHERE parent.output_kind='thread_summary'
                   AND (c.tenant_id,c.source_id,c.summary_id,c.record_id)=($1,$2,$5,ref.id)
            ) AND NOT EXISTS (
                SELECT 1 FROM engine_memory_derivation_edges e
                 WHERE (e.tenant_id,e.source_id,e.output_kind,e.output_id,e.input_id)=($1,$2,$4,$5,ref.id)
            )
       );
$$;

-- Called only to prove a fact inside a withheld document (or a withheld
-- ancestor). Untouched documents do not walk the lineage graph on compose.
CREATE FUNCTION engine_memory_withheld_fact_visible(
    tenant TEXT, source TEXT, fact TEXT, remaining_depth INT
) RETURNS BOOLEAN LANGUAGE plpgsql STABLE AS $$
DECLARE
    projection engine_memory_fact_projections%ROWTYPE;
BEGIN
    IF $4<=0 THEN
        RETURN false;
    END IF;
    SELECT f.* INTO projection FROM engine_memory_fact_projections f
     WHERE (f.tenant_id,f.source_id,f.fact_id)=($1,$2,$3) AND f.status<>'retired';
    IF NOT FOUND OR jsonb_array_length(projection.source_refs)=0 OR EXISTS (
        SELECT 1 FROM engine_memory_user_fact_controls c
         WHERE (c.tenant_id,c.source_id,c.fact_id)=($1,$2,$3) AND c.forgotten
    ) THEN
        RETURN false;
    END IF;

    RETURN NOT EXISTS (
        SELECT 1 FROM jsonb_array_elements_text(projection.source_refs) ref(id)
         WHERE NOT EXISTS (
             SELECT 1 FROM engine_summary_record_coverage c
             JOIN engine_memory_input_records r
                  ON (r.tenant_id,r.source_id,r.id)=(c.tenant_id,c.source_id,c.record_id)
             WHERE projection.output_kind='thread_summary'
               AND (c.tenant_id,c.source_id,c.summary_id,c.record_id)=($1,$2,projection.output_id,ref.id)
               AND c.status='active'
         ) AND NOT EXISTS (
             SELECT 1 FROM engine_memory_derivation_edges e
              WHERE (e.tenant_id,e.source_id,e.output_kind,e.output_id,e.input_id)=
                    ($1,$2,projection.output_kind,projection.output_id,ref.id) AND e.status='active'
                AND ((e.input_kind='thread_summary' AND EXISTS (
                     SELECT 1 FROM engine_summaries s WHERE (s.tenant_id,s.source_id,s.id)=($1,$2,e.input_id)
                       AND s.status='done' AND s.recall_eligible
                )) OR (e.input_kind='subject_memory' AND EXISTS (
                     SELECT 1 FROM engine_subject_memories m WHERE (m.tenant_id,m.source_id,m.id)=($1,$2,e.input_id)
                       AND m.status='active' AND m.recall_eligible
                )))
                AND CASE WHEN NOT engine_memory_output_withheld($1,$2,e.input_kind,e.input_id) THEN true
                         ELSE engine_memory_withheld_fact_visible(
                               $1,$2,engine_memory_fact_input($1,$2,$3,e.input_kind,e.input_id),$4-1)
                    END
         )
    );
END;
$$;

CREATE OR REPLACE VIEW engine_memory_eligible_facts AS
    SELECT f.*
      FROM engine_memory_fact_projections f
     WHERE CASE WHEN engine_memory_output_withheld(f.tenant_id,f.source_id,f.output_kind,f.output_id)
                THEN engine_memory_withheld_fact_visible(f.tenant_id,f.source_id,f.fact_id,16)
                ELSE true END
       AND ((f.output_kind='thread_summary' AND EXISTS (
                SELECT 1 FROM engine_summaries s
                 WHERE (s.tenant_id,s.source_id,s.id)=(f.tenant_id,f.source_id,f.output_id)
                   AND s.status='done' AND s.recall_eligible))
        OR (f.output_kind='subject_memory' AND EXISTS (
                SELECT 1 FROM engine_subject_memories m
                 WHERE (m.tenant_id,m.source_id,m.id)=(f.tenant_id,f.source_id,f.output_id)
                   AND m.status='active' AND m.recall_eligible)));

DROP FUNCTION engine_memory_fact_evidence_visible(TEXT,TEXT,TEXT,TEXT,JSONB);

-- Reserve document coverage slots for surviving facts even when the whole
-- prose must stay withheld. Generation continues to use the input views.
CREATE FUNCTION engine_memory_recall_document_visible(tenant TEXT, source TEXT, kind TEXT, id TEXT)
RETURNS BOOLEAN LANGUAGE plpgsql STABLE AS $$
BEGIN
    IF NOT engine_memory_output_withheld($1,$2,$3,$4) THEN
        RETURN true;
    END IF;
    RETURN EXISTS (
        SELECT 1 FROM engine_memory_dream_recall_facts f
         WHERE (f.tenant_id,f.source_id,f.output_kind,f.output_id)=($1,$2,$3,$4)
           AND f.fact_value IS NOT NULL AND NOT f.user_deprioritized
           AND (f.scope_kind<>'agent' OR f.user_pinned OR f.corrected_value IS NOT NULL
                OR engine_memory_agent_experience_ready(f.tenant_id,f.source_id,f.fact_id))
    );
END;
$$;

-- Old cached output used a different visibility rule for mixed documents.
UPDATE engine_memory_recall_epochs SET revision=revision+1;
