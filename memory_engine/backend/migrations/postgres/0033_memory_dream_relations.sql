-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

CREATE TABLE engine_memory_dream_relations (
    tenant_id          TEXT NOT NULL,
    source_id          TEXT NOT NULL,
    scope_id           BIGINT NOT NULL,
    left_fact_id       TEXT NOT NULL,
    right_fact_id      TEXT NOT NULL,
    relation           TEXT NOT NULL CHECK (relation IN ('equivalent','state_change','conflict','distinct','review')),
    policy_revision    TEXT NOT NULL,
    basis              TEXT NOT NULL CHECK (basis IN ('model','operator')),
    from_fact_id       TEXT,
    decided_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id,source_id,scope_id,left_fact_id,right_fact_id,policy_revision),
    FOREIGN KEY (tenant_id,source_id,scope_id)
        REFERENCES engine_memory_dream_scopes(tenant_id,source_id,scope_id) ON DELETE CASCADE,
    FOREIGN KEY (tenant_id,source_id,left_fact_id)
        REFERENCES engine_memory_fact_projections(tenant_id,source_id,fact_id) ON DELETE CASCADE,
    FOREIGN KEY (tenant_id,source_id,right_fact_id)
        REFERENCES engine_memory_fact_projections(tenant_id,source_id,fact_id) ON DELETE CASCADE,
    CHECK (left_fact_id < right_fact_id),
    CHECK ((relation='state_change')=(from_fact_id IS NOT NULL)),
    CHECK (from_fact_id IS NULL OR from_fact_id IN (left_fact_id,right_fact_id))
);

CREATE INDEX engine_memory_dream_left_fact_idx
    ON engine_memory_dream_relations(tenant_id,source_id,left_fact_id);
CREATE INDEX engine_memory_dream_right_fact_idx
    ON engine_memory_dream_relations(tenant_id,source_id,right_fact_id);

CREATE VIEW engine_memory_eligible_facts AS
    SELECT f.*
      FROM engine_memory_fact_projections f
     WHERE (f.output_kind='thread_summary' AND EXISTS (
                SELECT 1 FROM engine_summaries s
                 WHERE (s.tenant_id,s.source_id,s.id)=(f.tenant_id,f.source_id,f.output_id)
                   AND s.status='done' AND s.recall_eligible))
        OR (f.output_kind='subject_memory' AND EXISTS (
                SELECT 1 FROM engine_subject_memories m
                 WHERE (m.tenant_id,m.source_id,m.id)=(f.tenant_id,f.source_id,f.output_id)
                   AND m.status='active' AND m.recall_eligible));

CREATE FUNCTION engine_validate_memory_dream_relation()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
DECLARE
    allowed BOOLEAN;
BEGIN
    SELECT
        (a.scope_kind=s.scope_kind AND a.scope_key=s.scope_key
         AND b.scope_kind=s.scope_kind AND b.scope_key=s.scope_key)
        OR (
            NEW.relation IN ('equivalent','distinct','review') AND s.scope_kind='project'
            AND EXISTS (
                SELECT 1
                  FROM engine_memory_derivation_edges e
                 WHERE e.tenant_id=NEW.tenant_id AND e.source_id=NEW.source_id
                   AND e.status='active' AND e.output_kind='subject_memory'
                   AND e.input_kind='thread_summary' AND e.derivation_kind='project_memory'
                   AND (
                       (a.scope_kind='project' AND a.scope_key=s.scope_key AND b.scope_kind='thread'
                        AND e.output_id=a.output_id AND e.input_id=b.output_id AND a.source_refs ? b.output_id)
                    OR (b.scope_kind='project' AND b.scope_key=s.scope_key AND a.scope_kind='thread'
                        AND e.output_id=b.output_id AND e.input_id=a.output_id AND b.source_refs ? a.output_id)
                   )
            )
        )
      INTO allowed
      FROM engine_memory_dream_scopes s
      JOIN engine_memory_eligible_facts a ON (a.tenant_id,a.source_id,a.fact_id)=
                                              (NEW.tenant_id,NEW.source_id,NEW.left_fact_id)
      JOIN engine_memory_eligible_facts b ON (b.tenant_id,b.source_id,b.fact_id)=
                                              (NEW.tenant_id,NEW.source_id,NEW.right_fact_id)
     WHERE (s.tenant_id,s.source_id,s.scope_id)=(NEW.tenant_id,NEW.source_id,NEW.scope_id)
       AND a.project_partition_key IS NOT DISTINCT FROM NULLIF(s.project_partition_key,'')
       AND b.project_partition_key IS NOT DISTINCT FROM NULLIF(s.project_partition_key,'')
       AND a.status='active' AND b.status='active'
       AND (
           NEW.relation<>'state_change'
           OR (a.fact_key=b.fact_key AND a.fact_value IS DISTINCT FROM b.fact_value
               AND a.observed_at IS NOT NULL AND b.observed_at IS NOT NULL
               AND CASE WHEN NEW.from_fact_id=a.fact_id THEN a.observed_at<b.observed_at
                        ELSE b.observed_at<a.observed_at END)
       );
    IF allowed IS DISTINCT FROM true THEN
        RAISE EXCEPTION 'memory dream relation requires active evidence in its scope';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER engine_memory_dream_relation_scope
BEFORE INSERT OR UPDATE ON engine_memory_dream_relations
FOR EACH ROW EXECUTE FUNCTION engine_validate_memory_dream_relation();

CREATE VIEW engine_memory_recall_relations AS
    SELECT r.*
      FROM engine_memory_dream_relations r
      JOIN engine_memory_dream_scopes s USING (tenant_id,source_id,scope_id)
      JOIN engine_memory_eligible_facts a ON (a.tenant_id,a.source_id,a.fact_id)=
                                              (r.tenant_id,r.source_id,r.left_fact_id)
      JOIN engine_memory_eligible_facts b ON (b.tenant_id,b.source_id,b.fact_id)=
                                              (r.tenant_id,r.source_id,r.right_fact_id)
     WHERE a.status='active' AND b.status='active'
       AND s.published_revision=s.input_revision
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

-- Recall should change presentation only. Raw projections and their evidence
-- remain eligible for the authorized historical timeline.
CREATE VIEW engine_memory_dream_recall_facts AS
    SELECT f.*
      FROM engine_memory_eligible_facts f
     WHERE f.status IN ('active','uncertain')
       AND NOT EXISTS (
           SELECT 1 FROM engine_memory_recall_relations r
            WHERE (r.tenant_id,r.source_id,r.from_fact_id)=(f.tenant_id,f.source_id,f.fact_id)
              AND r.relation='state_change'
       );

CREATE INDEX engine_memory_dream_state_source_idx
    ON engine_memory_dream_relations(tenant_id,source_id,from_fact_id)
    WHERE relation='state_change';
