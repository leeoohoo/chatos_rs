-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

CREATE TABLE engine_memory_recall_epochs (
    tenant_id TEXT NOT NULL,
    source_id TEXT NOT NULL,
    revision BIGINT NOT NULL DEFAULT 1 CHECK (revision>0),
    PRIMARY KEY (tenant_id,source_id)
);

CREATE FUNCTION engine_memory_bump_recall_epoch(tenant TEXT, source TEXT)
RETURNS BIGINT LANGUAGE sql VOLATILE AS $$
    INSERT INTO engine_memory_recall_epochs(tenant_id,source_id) VALUES(tenant,source)
    ON CONFLICT (tenant_id,source_id) DO UPDATE
       SET revision=engine_memory_recall_epochs.revision+1
    RETURNING revision;
$$;

CREATE TABLE engine_memory_user_actions (
    tenant_id TEXT NOT NULL,
    source_id TEXT NOT NULL,
    operation_id UUID NOT NULL,
    scope_id BIGINT NOT NULL,
    target_fact_id TEXT NOT NULL,
    fact_key TEXT NOT NULL,
    value_hash TEXT NOT NULL,
    actor_id TEXT NOT NULL,
    action TEXT NOT NULL CHECK (action IN ('correct','pin','unpin','deprioritize','forget')),
    request_hash TEXT NOT NULL,
    correction_value TEXT,
    revision BIGINT NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id,source_id,operation_id),
    FOREIGN KEY (tenant_id,source_id,scope_id)
        REFERENCES engine_memory_dream_scopes(tenant_id,source_id,scope_id) ON DELETE CASCADE,
    FOREIGN KEY (tenant_id,source_id,target_fact_id)
        REFERENCES engine_memory_fact_projections(tenant_id,source_id,fact_id) ON DELETE CASCADE
);
CREATE INDEX engine_memory_user_action_fact_idx
    ON engine_memory_user_actions(tenant_id,source_id,target_fact_id);

CREATE TABLE engine_memory_user_controls (
    tenant_id TEXT NOT NULL,
    source_id TEXT NOT NULL,
    scope_id BIGINT NOT NULL,
    fact_key TEXT NOT NULL,
    value_hash TEXT NOT NULL,
    latest_operation UUID NOT NULL,
    revision BIGINT NOT NULL CHECK (revision>0),
    corrected_value TEXT,
    corrected_at TIMESTAMPTZ,
    pinned BOOLEAN NOT NULL DEFAULT false,
    deprioritized BOOLEAN NOT NULL DEFAULT false,
    forgotten BOOLEAN NOT NULL DEFAULT false,
    PRIMARY KEY (tenant_id,source_id,scope_id,fact_key,value_hash),
    FOREIGN KEY (tenant_id,source_id,scope_id)
        REFERENCES engine_memory_dream_scopes(tenant_id,source_id,scope_id) ON DELETE CASCADE,
    FOREIGN KEY (tenant_id,source_id,latest_operation)
        REFERENCES engine_memory_user_actions(tenant_id,source_id,operation_id) ON DELETE CASCADE,
    CHECK (NOT forgotten OR (corrected_value IS NULL AND NOT pinned)),
    CHECK ((corrected_value IS NULL)=(corrected_at IS NULL)),
    CHECK (corrected_value IS NULL OR char_length(corrected_value) BETWEEN 1 AND 2000)
);

CREATE FUNCTION engine_memory_control_value_hash(value JSONB)
RETURNS TEXT LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $$
    SELECT encode(sha256(convert_to(value::text,'UTF8')),'hex');
$$;

CREATE VIEW engine_memory_user_fact_controls AS
    SELECT f.tenant_id,f.source_id,f.fact_id,c.revision,c.corrected_value,
           c.pinned,c.deprioritized,c.forgotten,a.created_at AS changed_at,c.corrected_at
      FROM engine_memory_fact_projections f
      JOIN engine_memory_dream_scopes s ON (s.tenant_id,s.source_id,s.scope_kind,s.scope_key,s.project_partition_key)=
                                            (f.tenant_id,f.source_id,f.scope_kind,f.scope_key,COALESCE(f.project_partition_key,''))
      JOIN engine_memory_user_controls c ON (c.tenant_id,c.source_id,c.scope_id,c.fact_key,c.value_hash)=
                                              (s.tenant_id,s.source_id,s.scope_id,f.fact_key,
                                               engine_memory_control_value_hash(f.fact_value))
      JOIN engine_memory_user_actions a ON (a.tenant_id,a.source_id,a.operation_id)=
                                             (c.tenant_id,c.source_id,c.latest_operation);

-- Kept independently from generated IDs so a later summary cannot learn from
-- the same withdrawn evidence. Original transcript rows remain available on
-- their ordinary authorized history surface.
CREATE TABLE engine_memory_withheld_records (
    tenant_id TEXT NOT NULL,
    source_id TEXT NOT NULL,
    record_id TEXT NOT NULL,
    withheld_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY(tenant_id,source_id,record_id),
    FOREIGN KEY(tenant_id,source_id,record_id)
        REFERENCES engine_records(tenant_id,source_id,id) ON DELETE CASCADE
);

CREATE TABLE engine_memory_withheld_outputs (
    tenant_id TEXT NOT NULL,
    source_id TEXT NOT NULL,
    output_kind TEXT NOT NULL CHECK (output_kind IN ('thread_summary','subject_memory')),
    output_id TEXT NOT NULL,
    PRIMARY KEY(tenant_id,source_id,output_kind,output_id)
);

CREATE FUNCTION engine_memory_withhold_output(tenant TEXT, source TEXT, kind TEXT, id TEXT)
RETURNS VOID LANGUAGE sql VOLATILE AS $$
    WITH RECURSIVE downstream(output_kind,output_id) AS (
        SELECT kind,id
        UNION
        SELECT e.output_kind,e.output_id
          FROM engine_memory_derivation_edges e JOIN downstream d
            ON (e.input_kind,e.input_id)=(d.output_kind,d.output_id)
         WHERE (e.tenant_id,e.source_id)=(tenant,source)
    )
    INSERT INTO engine_memory_withheld_outputs(tenant_id,source_id,output_kind,output_id)
    SELECT tenant,source,output_kind,output_id FROM downstream
    ON CONFLICT DO NOTHING;
$$;

CREATE FUNCTION engine_memory_propagate_withheld_evidence()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    IF TG_TABLE_NAME='engine_summary_record_coverage' THEN
        IF EXISTS (SELECT 1 FROM engine_memory_withheld_records w
                    WHERE (w.tenant_id,w.source_id,w.record_id)=(NEW.tenant_id,NEW.source_id,NEW.record_id)) THEN
            PERFORM engine_memory_withhold_output(NEW.tenant_id,NEW.source_id,'thread_summary',NEW.summary_id);
        END IF;
    ELSE
        IF EXISTS (SELECT 1 FROM engine_memory_withheld_outputs w
                    WHERE (w.tenant_id,w.source_id,w.output_kind,w.output_id)=
                          (NEW.tenant_id,NEW.source_id,NEW.input_kind,NEW.input_id)) THEN
            PERFORM engine_memory_withhold_output(NEW.tenant_id,NEW.source_id,NEW.output_kind,NEW.output_id);
        END IF;
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER engine_memory_withheld_coverage
AFTER INSERT ON engine_summary_record_coverage
DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION engine_memory_propagate_withheld_evidence();
CREATE CONSTRAINT TRIGGER engine_memory_withheld_derivation
AFTER INSERT ON engine_memory_derivation_edges
DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION engine_memory_propagate_withheld_evidence();

CREATE OR REPLACE VIEW engine_memory_dream_recall_facts AS
    SELECT f.*
      FROM engine_memory_eligible_facts f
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
       AND NOT EXISTS (
           SELECT 1 FROM engine_memory_withheld_outputs w
            WHERE (w.tenant_id,w.source_id,w.output_kind,w.output_id)=
                  (f.tenant_id,f.source_id,f.output_kind,f.output_id)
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
