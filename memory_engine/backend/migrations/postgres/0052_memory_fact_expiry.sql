-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

CREATE TABLE engine_memory_fact_expirations (
    tenant_id TEXT NOT NULL,
    source_id TEXT NOT NULL,
    fact_id TEXT NOT NULL,
    expires_at TIMESTAMPTZ NOT NULL,
    fenced_at TIMESTAMPTZ,
    PRIMARY KEY (tenant_id,source_id,fact_id),
    FOREIGN KEY (tenant_id,source_id,fact_id)
        REFERENCES engine_memory_fact_projections(tenant_id,source_id,fact_id) ON DELETE CASCADE,
    CHECK (fenced_at IS NULL OR fenced_at>=expires_at)
);

CREATE INDEX engine_memory_fact_expiry_due_idx
    ON engine_memory_fact_expirations (expires_at,tenant_id,source_id,fact_id) WHERE fenced_at IS NULL;
CREATE INDEX engine_memory_fact_expiry_source_idx
    ON engine_memory_fact_expirations (tenant_id,source_id,expires_at) WHERE fenced_at IS NULL;

CREATE OR REPLACE VIEW engine_memory_dream_recall_facts AS
    SELECT f.*,c.corrected_value,COALESCE(c.pinned,false) AS user_pinned,
           COALESCE(c.deprioritized,false) AS user_deprioritized,c.changed_at AS user_changed_at,
           expiry.expires_at
      FROM engine_memory_eligible_facts f
      LEFT JOIN engine_memory_user_fact_controls c USING (tenant_id,source_id,fact_id)
      LEFT JOIN engine_memory_fact_expirations expiry USING (tenant_id,source_id,fact_id)
     WHERE (f.status IN ('active','uncertain') OR (f.status='superseded' AND c.corrected_value IS NOT NULL))
       AND NOT COALESCE(c.forgotten,false)
       AND (expiry.expires_at IS NULL OR expiry.expires_at>now() OR c.pinned OR c.corrected_value IS NOT NULL)
       AND (c.corrected_value IS NOT NULL OR NOT engine_memory_fact_has_successor(f.tenant_id,f.source_id,f.fact_id));

-- Freeze the original facts and their effective bounds together. A resumed
-- generation gets the same evidence even after its source observations expire.
CREATE FUNCTION engine_memory_generation_document(tenant TEXT, source TEXT, kind TEXT, output TEXT,
                                                   archived JSONB, payload JSONB)
RETURNS JSONB LANGUAGE plpgsql STABLE AS $$
DECLARE
    bounds JSONB;
    collection TEXT;
    facts JSONB;
BEGIN
    IF payload->>'schema_version' IS DISTINCT FROM 'memory_payload_v1' THEN
        RETURN archived;
    END IF;
    SELECT jsonb_object_agg(expiry.fact_id,expiry.expires_at) INTO bounds
      FROM engine_memory_fact_projections f
      JOIN engine_memory_fact_expirations expiry USING (tenant_id,source_id,fact_id)
     WHERE (f.tenant_id,f.source_id,f.output_kind,f.output_id)=($1,$2,$3,$4);
    IF bounds IS NULL THEN
        RETURN archived;
    END IF;
    FOREACH collection IN ARRAY ARRAY['completed','decisions','open_items','blockers',
                                      'artifacts','constraints','stable_preferences','uncertainties'] LOOP
        SELECT jsonb_agg(CASE WHEN bounds ? (fact->>'fact_id')
                             THEN fact || jsonb_build_object('expires_at',bounds->(fact->>'fact_id'))
                             ELSE fact END ORDER BY ordinal) INTO facts
          FROM jsonb_array_elements(payload->collection) WITH ORDINALITY AS items(fact,ordinal);
        payload := jsonb_set(payload,ARRAY[collection],COALESCE(facts,'[]'::jsonb));
    END LOOP;
    payload := jsonb_set(payload,ARRAY['current_goal'],'null'::jsonb);
    RETURN archived || jsonb_build_object(CASE WHEN kind='thread_summary' THEN 'summary_text' ELSE 'text' END,
                                          ''::text,'structured_payload',payload);
END;
$$;
