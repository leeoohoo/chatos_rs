-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

CREATE TABLE engine_memory_dream_generation_evidence (
    tenant_id TEXT NOT NULL,
    source_id TEXT NOT NULL,
    generation_id TEXT NOT NULL,
    fact_id TEXT NOT NULL,
    PRIMARY KEY (tenant_id,source_id,generation_id,fact_id),
    FOREIGN KEY (tenant_id,source_id,generation_id)
        REFERENCES engine_generation_commits(tenant_id,source_id,generation_id) ON DELETE CASCADE,
    FOREIGN KEY (tenant_id,source_id,fact_id)
        REFERENCES engine_memory_fact_projections(tenant_id,source_id,fact_id) ON DELETE CASCADE
);

CREATE INDEX engine_memory_dream_generation_evidence_fact_idx
    ON engine_memory_dream_generation_evidence(tenant_id,source_id,fact_id);

ALTER TABLE engine_memory_dream_relations ADD COLUMN withdrawn_at TIMESTAMPTZ;

DROP TRIGGER engine_memory_dream_relation_scope ON engine_memory_dream_relations;
CREATE TRIGGER engine_memory_dream_relation_scope
BEFORE INSERT OR UPDATE OF tenant_id,source_id,scope_id,left_fact_id,right_fact_id,relation,from_fact_id
ON engine_memory_dream_relations
FOR EACH ROW EXECUTE FUNCTION engine_validate_memory_dream_relation();

CREATE OR REPLACE VIEW engine_memory_recall_relations AS
    SELECT r.*
      FROM engine_memory_dream_relations r
      JOIN engine_memory_dream_scopes s USING (tenant_id,source_id,scope_id)
      JOIN engine_memory_eligible_facts a ON (a.tenant_id,a.source_id,a.fact_id)=
                                              (r.tenant_id,r.source_id,r.left_fact_id)
      JOIN engine_memory_eligible_facts b ON (b.tenant_id,b.source_id,b.fact_id)=
                                              (r.tenant_id,r.source_id,r.right_fact_id)
     WHERE a.status='active' AND b.status='active' AND s.published_revision IS NOT NULL
       AND r.withdrawn_at IS NULL
       AND r.relation IN ('equivalent','state_change','conflict')
       AND (
           a.scope_kind=b.scope_kind
           OR EXISTS (
               SELECT 1 FROM engine_memory_derivation_edges e
                WHERE e.tenant_id=r.tenant_id AND e.source_id=r.source_id
                  AND e.status='active' AND e.derivation_kind='project_memory'
                  AND ((e.output_id=a.output_id AND e.input_id=b.output_id)
                    OR (e.output_id=b.output_id AND e.input_id=a.output_id))
           )
       );

CREATE OR REPLACE FUNCTION engine_memory_recall_annotation(tenant TEXT, source TEXT, fact TEXT)
RETURNS TABLE(equivalent_ids TEXT[],conflicted BOOLEAN)
LANGUAGE sql STABLE AS $$
    SELECT COALESCE(array_agg(DISTINCT peer.fact_id)
                    FILTER (WHERE r.relation='equivalent'),ARRAY[]::text[]),
           COALESCE(bool_or(r.relation='conflict'),false)
      FROM engine_memory_recall_relations r
      JOIN engine_memory_dream_recall_facts peer
        ON (peer.tenant_id,peer.source_id,peer.fact_id)=
           (r.tenant_id,r.source_id,CASE WHEN r.left_fact_id=fact THEN r.right_fact_id ELSE r.left_fact_id END)
     WHERE r.tenant_id=tenant AND r.source_id=source
       AND (r.left_fact_id=fact OR r.right_fact_id=fact)
       AND r.relation IN ('equivalent','conflict');
$$;
