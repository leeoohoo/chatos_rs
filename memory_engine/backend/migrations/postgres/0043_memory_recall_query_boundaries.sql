-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

-- Keep scoped lookups parameterized. Expanding every historical/lineage join
-- into each online shortlist causes Postgres to spend more time planning than
-- reading the facts themselves.
CREATE FUNCTION engine_memory_fact_has_successor(tenant TEXT, source TEXT, fact TEXT)
RETURNS BOOLEAN LANGUAGE plpgsql STABLE AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM engine_memory_dream_relations r
         WHERE (r.tenant_id,r.source_id,r.from_fact_id)=($1,$2,$3)
           AND r.relation='state_change' AND r.withdrawn_at IS NULL
    ) THEN
        RETURN false;
    END IF;
    RETURN EXISTS (
        SELECT 1 FROM engine_memory_recall_relations r
         WHERE (r.tenant_id,r.source_id,r.from_fact_id)=($1,$2,$3)
           AND r.relation='state_change'
    );
END;
$$;

CREATE FUNCTION engine_memory_agent_experience_ready(tenant TEXT, source TEXT, fact TEXT)
RETURNS BOOLEAN LANGUAGE sql STABLE AS $$
    SELECT EXISTS (
        SELECT 1 FROM engine_memory_agent_stable_experiences e
         WHERE (e.tenant_id,e.source_id,e.fact_id)=($1,$2,$3)
    );
$$;

CREATE OR REPLACE VIEW engine_memory_dream_recall_facts AS
    SELECT f.* FROM engine_memory_eligible_facts f
      LEFT JOIN engine_memory_user_fact_controls c USING (tenant_id,source_id,fact_id)
     WHERE (f.status IN ('active','uncertain') OR (f.status='superseded' AND c.corrected_value IS NOT NULL))
       AND NOT COALESCE(c.forgotten,false)
       AND (c.corrected_value IS NOT NULL OR NOT engine_memory_fact_has_successor(f.tenant_id,f.source_id,f.fact_id));

CREATE OR REPLACE FUNCTION engine_memory_recall_annotation(tenant TEXT, source TEXT, fact TEXT)
RETURNS TABLE(equivalent_ids TEXT[],conflicted BOOLEAN)
LANGUAGE plpgsql STABLE AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM engine_memory_dream_relations r
         WHERE (r.tenant_id,r.source_id)=($1,$2) AND $3 IN (r.left_fact_id,r.right_fact_id)
           AND r.relation IN ('equivalent','conflict') AND r.withdrawn_at IS NULL
    ) THEN
        RETURN QUERY SELECT ARRAY[]::text[],false;
        RETURN;
    END IF;
    RETURN QUERY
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
END;
$$;
